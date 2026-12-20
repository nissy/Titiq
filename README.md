<p align="center">
  <img src="src/data/images/icon.svg" width="112" height="112">
</p>

# Titiq

Titiq（ティティック）は、[Mozkey](https://github.com/koyasi777/mozkey)
（koyasi777）をもとにした、[Mozc](https://github.com/google/mozc) の非公式の
派生版です。macOS 用の日本語入力ソフトです。Google、Mozc、Mozkey の公式配布物
ではありません。

Titiq (pronounced "tee-tick") is a Japanese input method for macOS, an
unofficial derivative of Mozc by way of Mozkey. It is not an official product
of Google, Mozc or Mozkey.

macOS is the only target for now. Android and iOS may follow later.

## Development

The [project plan (#124)](https://github.com/nissy/Titiq/issues/124) tracks
[phase 2-C verification (#139)](https://github.com/nissy/Titiq/issues/139),
including [Swift input parity (#223)](https://github.com/nissy/Titiq/issues/223).
Before changing input behavior, check the [documentation rules](docs/titiq_quality.md#ドキュメントの運用)
and [which controller owns the change](docs/titiq_swift_design.md#旧受け口と-swift-版の併存と撤去).

## Requirements

- macOS 12 or later.
- [Xcode](https://apps.apple.com/us/app/xcode/id497799835) 16.0 or later.
  The Command Line Tools alone are not enough.
- [Bazelisk](https://github.com/bazelbuild/bazelisk). It runs the Bazel
  version set in [src/.bazeliskrc](src/.bazeliskrc).
- Python 3.12 or later. The script that prepares the dictionary (see below)
  runs the first of `python3.12`, `python3` and `python` on `PATH` that is
  3.12 or later, whichever Python starts it.
- SwiftLint 0.61.0 and buildifier 10.2.0, for the checks.

```sh
brew install bazelisk swiftlint buildifier
```

## Build

The dictionary files that the build uses are generated and not committed.
Prepare them once after cloning, and again when you want to refresh them:

```sh
git clone https://github.com/nissy/titiq.git
cd titiq/src
python3 ../tools/dictionary/prepare_daily_dictionary.py
```

Then build the installer package in `src/`:

```sh
bazelisk build package --config release_build --define=TITIQ_INSTALLABLE=1
```

The package is `src/bazel-bin/mac/Titiq.pkg`. It contains binaries for the CPU
of the build machine. Add `--macos_cpus=x86_64,arm64` for a Universal package.
The default input controller is Objective-C++. For a Swift test package,
add `--define=TITIQ_SWIFT_INPUT=1` to the build command.
See [docs/build_mozc_in_osx.md](docs/build_mozc_in_osx.md) for details,
including a package with local Zenz inference.

Personal Bazel settings can go in `src/user.bazelrc`, which git ignores. To
override an option that [src/.bazelrc](src/.bazelrc) sets in a config, such as
the disk cache, write it in the same config: `build:macos_env --disk_cache=...`.

## Check

Run the standard local checks from the repository root:

```sh
tools/check.zsh
```

It checks the Swift input boundaries, runs SwiftLint `--strict`, buildifier,
Bazel tests selected from changes under `src/` and their linked inputs, the pre-install check `tools/titiq_verify/verify.zsh`, and `vm-e2e`.
The VM stage builds its own package and types into TextEdit in a throwaway macOS VM
(`tools/titiq_vm/e2e_textedit.zsh`). It ends with one PASS, FAIL or SKIP line
per stage.

Changes to the Swift state table select [both input tests](docs/titiq_verification.md#swift-input-tests).
LiveEditor uses Objective-C++ even for a Swift change. To check Swift in a
real app, [pass the Swift package to the VM](docs/titiq_vm.md#run-the-check).

| Option | Effect |
| :-- | :-- |
| `--all` | Select all Bazel tests except those tagged `manual` or `nomac`, and request `vm-e2e` regardless of changes. |
| `--base=<ref>` | Compare with `<ref>` instead of `main`. |
| `--no-verify` | Skip `verify.zsh`. |
| `--no-vm` | Skip `vm-e2e` and the tests that open windows in a VM. |
| `--lint-only` | Run the input boundary checks, SwiftLint and buildifier. |

`vm-e2e` runs when something under `src/` or `tools/titiq_vm/` changed. It
is skipped when Tart or the golden VM is missing, or when two macOS VMs run
already. See [docs/titiq_vm.md](docs/titiq_vm.md) to set it up, and
[docs/titiq_verification.md](docs/titiq_verification.md) for the scenarios
and their results.

The GitHub Actions workflows run only when started by hand. Checks are run
locally.

## Install and try it

After the checks pass, the user can install the verified package for a final
check in real apps. For Swift, follow the [trial and rollback guidance](docs/titiq_swift_design.md#基本の仕上げから配布切替まで).
Never install a VM trace package on the host. If the verified package is
the one in `src/bazel-bin`, open it with:

```sh
open src/bazel-bin/mac/Titiq.pkg
```

A first installation ends with a logout; an upgrade does not. Answer macOS's
question about enabling Titiq with 許可 (Allow) before you log out.

## More

- [CONTRIBUTING.md](CONTRIBUTING.md): how changes are made.
- [docs/build_mozc_in_osx.md](docs/build_mozc_in_osx.md): building on macOS.
- [docs/titiq_verification.md](docs/titiq_verification.md): the local checks.
- [docs/titiq_vm.md](docs/titiq_vm.md): the throwaway VM for install checks.
- [src/mac/TITIQ_MACOS_INSTALL_TESTING.md](src/mac/TITIQ_MACOS_INSTALL_TESTING.md):
  installer tests.
- [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
