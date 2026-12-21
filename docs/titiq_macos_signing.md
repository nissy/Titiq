# Signing and notarizing the macOS installer

An installer signed with Developer ID and notarized by Apple opens with a
double click, without Gatekeeper's warning. Its signature is the same from
build to build, unlike the ad hoc signature of ordinary builds.

Ordinary builds, `tools/check.zsh` and the VM check do not sign and need
nothing of this.

## Once

1. Two certificates in the login keychain, with their private keys:
   `Developer ID Application` (signs the apps) and `Developer ID Installer`
   (signs the package). Only the Account Holder can create them, at
   [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/certificates/list).
   `3rd Party Mac Developer Installer` is for the Mac App Store and does not
   work here.
2. An app-specific password for the Apple ID, from
   [account.apple.com](https://account.apple.com). One password serves every
   project.
3. A `.envrc` at the top of the repository. It holds a password: it must stay
   git-ignored and is never committed.

   ```sh
   export APPLE_ID=...          # the Apple ID
   export APPLE_PASSWORD=...    # the app-specific password
   export DEVELOPMENT_TEAM=...  # the team ID, 10 characters
   ```

   `tools/release/macos_sign_notarize.zsh` reads this file itself when
   `APPLE_ID` is not set, so direnv is not needed. The names of the
   certificates are not written in the repository:
   `TITIQ_CODESIGN_IDENTITY` and `TITIQ_INSTALLER_IDENTITY` override the
   defaults `Developer ID Application` and `Developer ID Installer` when the
   keychain holds more than one of a kind.

## Select the input controller

The [signing script](../tools/release/macos_sign_notarize.zsh)
uses the default Objective-C++ controller unless Bazel settings override
it. One way to select Swift without tracing for verification is to use a
dedicated checkout with `build:release_build --define=TITIQ_SWIFT_INPUT=1` in its
[local Bazel settings](build_mozc_in_osx.md#personal-bazel-settings).
Leave `TITIQ_SWIFT_TRACE` unset. The setting affects **every** release build
in that checkout. Record the chosen flags, commit and SHA-256 of the
stapled package. The trace check alone cannot distinguish the two controllers.

The [VM-only trace procedure](titiq_vm.md#trace-a-combined-commit-in-textedit)
enables Swift and diagnostic recording together. Never distribute that package.

## Each release

Complete the [one-time setup](#once) and [choose the controller](#select-the-input-controller).
In this checkout, [prepare the dictionary](build_mozc_in_osx.md#prepare-the-dictionary)
and [stage the Zenz model](../src/mac/installer/zenz_runtime/README.md#stage-the-model).
The signed build requires both. Run the following steps from the repository
root, one at a time. Stop if a step fails. Wait for Apple to accept the
submission before stapling.

```sh
tools/release/macos_sign_notarize.zsh build
tools/release/macos_sign_notarize.zsh notarize --wait
tools/release/macos_sign_notarize.zsh staple
```

- `build` builds the Universal package with the Zenz runtime, signs it,
  checks that every Mach-O file in it has a Developer ID signature with the
  hardened runtime and a secure timestamp, and copies it to
  `dist/Titiq_v<version>[_<word>]_<commit>_signed_macos_universal.pkg`.
  To label the package, append e.g. `--name=trial` to `build`.
  The first time, macOS asks whether `codesign` and
  `productsign` may use the keys.
- `notarize` uploads the package to Apple's notary service. Without `--wait`
  it returns at once; `status` asks for the answer later and prints Apple's
  log when the package was rejected.
- `staple` attaches the ticket to the package, so that it is accepted without
  a network connection, and checks it as Gatekeeper does
  (`spctl --assess --type install`).

The package and the submission of the last run are remembered in
`dist/.macos_release_state`; `notarize`, `status` and `staple` also take them
as an argument.

## How the build signs

`--define CODESIGN=release` selects the release identities of
`src/config.bzl`, which are the Make variables `TITIQ_CODESIGN_IDENTITY` and
`TITIQ_INSTALLER_IDENTITY`, given with `--define`.
`src/mac/tweak_installer_files.py` signs `titiq_zenz_scorer` and then
every bundle from the inside out; `src/mac/build_package.py` signs the
package with `productsign`.
