# How to build Titiq on macOS

<!-- disableFinding(LINK_RELATIVE_G3DOC) -->

## Summary

These commands build a local package. For installation on the host,
follow the [release procedure](titiq_macos_signing.md#each-release) and
[install the verified package](../README.md#インストール).
Use the stapled package in `dist/` reported by `ready to hand out:`.
Check its SHA-256 against the release record, and its
[input controller](titiq_macos_signing.md#the-input-controller-in-the-package).
Never install the Bazel output or a VM trace package on the host.
For Swift, see the [trial and rollback guidance](titiq_swift_design.md#基本の仕上げから配布切替まで).

```
git clone https://github.com/nissy/titiq.git
cd titiq/src
python3 ../tools/dictionary/prepare_daily_dictionary.py
bazelisk build package --config release_build --define=TITIQ_INSTALLABLE=1
```

For a package that includes local Zenz inference, build and stage the runtime first and add `--define=macos_zenz_runtime=1 --macos_cpus=x86_64,arm64` to the package build. See the [runtime build instructions](../src/mac/installer/zenz_runtime/README.md).

💡 With the above build steps, the target CPU architecture of the binaries in
`Titiq.pkg` is the same as the CPU architecture of the build environment. That
is, if you build Mozc on arm64 environment, `Titiq.pkg` contains arm64 binaries.
See the
["how to specify target CPU architectures"](#how-to-specify-target-cpu-architectures)
section below about how to do cross build.

## Setup

### System Requirements

64-bit macOS 12 and later versions are supported.

### Software Requirements

Building on Mac requires the following software.

*   [Xcode](https://apps.apple.com/us/app/xcode/id497799835)
    *   Xcode 16.0 or later
    *   ⚠️Xcode Command Line Tools aren't sufficient.
*   [Bazelisk](https://github.com/bazelbuild/bazelisk)
    *   Bazelisk is a wrapper of [Bazel](https://bazel.build/) to use the
        specific version of Bazel.
    *   [src/.bazeliskrc](../src/.bazeliskrc) controls which version of Bazel is
        used.
*   Python 3.12 or later. The script that prepares the dictionary runs the
    first of `python3.12`, `python3` and `python` on `PATH` that is 3.12 or
    later, whichever Python starts it.
*   SwiftLint 0.61.0 and buildifier 10.2.0, for the checks run by
    [tools/check.zsh](../tools/check.zsh).

With [Homebrew](https://brew.sh/), all but Xcode and Python can be installed
as follows.

```
brew install bazelisk swiftlint buildifier
```

`build_tools/update_deps.py` does not need to be run.

## Get the Code

You can download the Titiq source code as follows:

```
git clone https://github.com/nissy/titiq.git
cd titiq/src
```

Run the dictionary and Bazel commands below from `src/`.

### Prepare the dictionary

The dictionary files used by the build are generated and not committed to Git.
Prepare them once after cloning, and again when you want to refresh them.

```
python3 ../tools/dictionary/prepare_daily_dictionary.py
```

This step downloads the source dictionaries and generates the files.

--------------------------------------------------------------------------------

## Build with Bazel

### Build installer

```
bazelisk build package --config release_build --define=TITIQ_INSTALLABLE=1
```

Bazel generates `Titiq.pkg` under `src/bazel-bin/mac/`. The input controller is
the Swift one; no option selects another ([#226](https://github.com/nissy/Titiq/issues/226)).

#### How to specify target CPU architectures

To build an Intel64 macOS binary regardless of the host CPU architecture.

```
bazelisk build package --config release_build --define=TITIQ_INSTALLABLE=1 --macos_cpus=x86_64
```

To build a Universal macOS Binary both x86_64 and arm64.

```
bazelisk build package --config release_build --define=TITIQ_INSTALLABLE=1 --macos_cpus=x86_64,arm64
```

### Personal Bazel settings

Put machine-specific options in `src/user.bazelrc`, which Git ignores and
[src/.bazelrc](../src/.bazelrc) imports. Options that `src/.bazelrc` sets in a
config, such as the disk cache in `macos_env`, have to be overridden in the
same config:

```
build:macos_env --disk_cache=/path/to/cache
```

### Unit tests

From the repository root, follow the [pull request checklist](titiq_verification.md#pull-request-checklist).
GitHub Actions runs lint on pull requests. Run the affected tests, conversion
comparison and Swift LiveEditor checks locally on the same commit.

### Edit src/config.bzl

Keep changes to the tracked `src/config.bzl` visible to Git. Use
[personal Bazel settings](#personal-bazel-settings) for local options.
If you previously set the assume-unchanged bit, clear it from the
repository root and inspect the working copy before switching branches.

```
git update-index --no-assume-unchanged src/config.bzl
git diff HEAD -- src/config.bzl
```

--------------------------------------------------------------------------------

## Build with GYP (deprecated):

⚠️ The GYP build is deprecated and no longer supported.

Please check the previous version for more information.
https://github.com/google/mozc/blob/3.33.6089/docs/build_mozc_in_osx.md#build-with-gyp-maintenance-mode
