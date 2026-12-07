<p align="center">
  <img src="src/data/images/icon.svg" width="112" height="112">
</p>

# Mozcot

Mozcot is a Japanese input method for macOS based on
[Mozc](https://github.com/google/mozc). It is not an official Google product.

macOS is the only target for now. Android and iOS may follow later.

## Requirements

- macOS 12 or later.
- [Xcode](https://apps.apple.com/us/app/xcode/id497799835) 16.0 or later.
  The Command Line Tools alone are not enough.
- [Bazelisk](https://github.com/bazelbuild/bazelisk). It runs the Bazel
  version set in [src/.bazeliskrc](src/.bazeliskrc).
- Python 3.12 or later.
- SwiftLint 0.61.0 and buildifier 10.2.0, for the checks.
- PowerShell (`pwsh`), only to prepare the dictionary (see below). Its
  scripts run the first of `python3.12`, `python3` and `python` on `PATH`
  that is 3.12 or later.

```sh
brew install bazelisk powershell swiftlint buildifier
```

Qt is not needed.

## Build

The dictionary files that the build uses are generated and not committed.
Prepare them once after cloning, and again when you want to refresh them:

```sh
git clone https://github.com/nissy/mozcot.git
cd mozcot/src
pwsh -File ../tools/dictionary/prepare_daily_dictionary.ps1
```

Then build the installer package in `src/`:

```sh
bazelisk build package --config release_build --define=MOZCOT_INSTALLABLE=1
```

The package is `src/bazel-bin/mac/Mozc.pkg`. It contains binaries for the CPU
of the build machine. Add `--macos_cpus=x86_64,arm64` for a Universal package.
See [docs/build_mozc_in_osx.md](docs/build_mozc_in_osx.md) for details,
including a package with local Zenz inference.

Personal Bazel settings can go in `src/user.bazelrc`, which git ignores. To
override an option that [src/.bazelrc](src/.bazelrc) sets in a config, such as
the disk cache, write it in the same config: `build:macos_env --disk_cache=...`.

## Check

Run every local check from the repository root:

```sh
tools/check.zsh
```

It runs SwiftLint `--strict`, buildifier, the Bazel tests that the change can
affect, the pre-install check `tools/mozcot_verify/verify.zsh`, and `vm-e2e`:
it installs the package in a throwaway macOS VM and types into TextEdit there
(`tools/mozcot_vm/e2e_textedit.zsh`). It ends with one PASS, FAIL or SKIP line
per stage.

| Option | Effect |
| :-- | :-- |
| `--all` | Run every macOS test, and `vm-e2e` whatever changed. |
| `--base=<ref>` | Compare with `<ref>` instead of `main`. |
| `--no-verify` | Skip `verify.zsh`. |
| `--no-vm` | Skip `vm-e2e`. |
| `--lint-only` | Run only SwiftLint and buildifier. |

`vm-e2e` runs when something under `src/` or `tools/mozcot_vm/` changed. It
is skipped when Tart or the golden VM is missing, or when two macOS VMs run
already. See [docs/mozcot_vm.md](docs/mozcot_vm.md) to set it up, and
[docs/mozcot_verification.md](docs/mozcot_verification.md) for the scenarios
and their results.

The GitHub Actions workflows run only when started by hand. Checks are run
locally.

## Install and try it

`verify.zsh` does not replace real use. After the checks pass, install the
package and type in real apps:

```sh
open src/bazel-bin/mac/Mozc.pkg
```

After a fresh install, log out and back in if `Hiragana (Mozcot)` does not
appear in the input source menu.

## More

- [CONTRIBUTING.md](CONTRIBUTING.md): how changes are made.
- [docs/build_mozc_in_osx.md](docs/build_mozc_in_osx.md): building on macOS.
- [docs/mozcot_verification.md](docs/mozcot_verification.md): the local checks.
- [docs/mozcot_vm.md](docs/mozcot_vm.md): the throwaway VM for install checks.
- [src/mac/MOZCOT_MACOS_INSTALL_TESTING.md](src/mac/MOZCOT_MACOS_INSTALL_TESTING.md):
  installer tests.
- [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
