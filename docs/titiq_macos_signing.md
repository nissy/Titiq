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

## The input controller in the package

Every build has the Swift input, whatever the local Bazel settings say
([#226](https://github.com/nissy/Titiq/issues/226)). To see which input a
package has, whatever its name says:

```sh
tools/release/check_input_package.zsh /path/to/Titiq.pkg
```

It stops when a slice of `Titiq.app` is not the Swift input, still has the
one before it, or records input. These call it, so that a package from an
older checkout stops there:

- `build`, `notarize`, `staple` and `check` of the
  [signing script](../tools/release/macos_sign_notarize.zsh);
- `verify_release_package.zsh`, which the Zenz package workflows run, and the
  package jobs of `macos.yaml`;
- `tools/titiq_vm/run.zsh`, for every `--put` package with `Titiq.app`,
  whatever its name, and so `e2e_textedit.zsh` and the `vm-e2e` stage.

`check_input_package_test.zsh` next to it tests the check and these callers.
Older checkouts, and workflows started on older branches, have neither the
fixed build nor this check: never make a package to hand out there.

The [VM-only trace procedure](titiq_vm.md#trace-a-combined-commit-in-textedit)
enables diagnostic recording. Never distribute that package.

## Each release

Complete the [one-time setup](#once).
In this checkout, [prepare the dictionary](build_mozc_in_osx.md#prepare-the-dictionary)
and [stage the Zenz and rinna models](../src/mac/installer/zenz_runtime/README.md#stage-the-model).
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

## Publish

A package from before Swift was published three times as v3.0.0, because
nothing looked into the file at this step. Nothing in GitHub stops an upload,
so follow these steps each time, from an up-to-date checkout of `main`.
Publishing needs the owner's approval.

1. Before the upload, check the stapled file under the name that `build` gave
   it, together with the renamed copy to upload:

   ```sh
   git fetch origin main
   tools/release/macos_sign_notarize.zsh check \
     dist/Titiq_v<version>_<commit>_signed_macos_universal.pkg \
     publish/Titiq_v<version>_macos_universal.pkg
   ```

   `check` stops unless the commit in the name is in `origin/main` without
   local changes, both slices have the Swift input, the signatures, the ticket
   and Gatekeeper's answer are good, and the copy is byte for byte the same.
   It says `may be published` only when a copy was named.
   The commit is read from the file name, so never rename the file in `dist/`.
2. Record the commit and the SHA-256 that it prints in the release notes, and
   write `SHA256SUMS.txt` from the copy to upload.
3. After the upload, download the asset again into a new folder and run the
   same `check` with the downloaded file in place of the copy. If it stops,
   the release has the wrong file: say so at once, and replace the asset only
   with the owner's approval.
4. Compare the downloaded `SHA256SUMS.txt` and the digest that GitHub shows
   with the recorded SHA-256.

## The remembered package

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
