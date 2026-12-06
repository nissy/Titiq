# How to build Mozcot on macOS

<!-- disableFinding(LINK_RELATIVE_G3DOC) -->

## Summary

If you are not sure what the following commands do, please check the
descriptions below and make sure the operations before running them.

```
git clone https://github.com/nissy/mozcot.git
cd mozcot/src
pwsh -File ../tools/dictionary/prepare_daily_dictionary.ps1
bazelisk build package --config release_build --define=MOZCOT_INSTALLABLE=1
open bazel-bin/mac/Mozc.pkg
```

For a package that includes local Zenz inference, build and stage the runtime first and add `--define=macos_zenz_runtime=1 --macos_cpus=x86_64,arm64` to the package build. See the [runtime build instructions](../src/mac/installer/zenz_runtime/README.md).

💡 With the above build steps, the target CPU architecture of the binaries in
`Mozc.pkg` is the same as the CPU architecture of the build environment. That
is, if you build Mozc on arm64 environment, `Mozc.pkg` contains arm64 binaries.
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
*   Python 3.12 or later.
*   PowerShell (`pwsh`), to prepare the dictionary. Its scripts run the first
    of `python3.12`, `python3` and `python` on `PATH` that is 3.12 or later.
*   SwiftLint 0.61.0 and buildifier 10.2.0, for the checks run by
    [tools/check.zsh](../tools/check.zsh).

With [Homebrew](https://brew.sh/), all but Xcode and Python can be installed
as follows. `powershell` is a formula, not a cask.

```
brew install bazelisk powershell swiftlint buildifier
```

Qt is not needed, and `build_tools/update_deps.py` does not need to be run.

## Get the Code

You can download the Mozcot source code as follows:

```
git clone https://github.com/nissy/mozcot.git
cd mozcot/src
```

Hereafter you can do all the operations without changing directory.

### Prepare the dictionary

The dictionary files used by the build are generated and not committed to Git.
Prepare them once after cloning, and again when you want to refresh them.

```
pwsh -File ../tools/dictionary/prepare_daily_dictionary.ps1
```

This step downloads the source dictionaries and generates the files.

--------------------------------------------------------------------------------

## Build with Bazel

### Build installer

```
bazelisk build package --config release_build --define=MOZCOT_INSTALLABLE=1
open bazel-bin/mac/Mozc.pkg
```

#### How to specify target CPU architectures

To build an Intel64 macOS binary regardless of the host CPU architecture.

```
bazelisk build package --config release_build --define=MOZCOT_INSTALLABLE=1 --macos_cpus=x86_64
open bazel-bin/mac/Mozc.pkg
```

To build a Universal macOS Binary both x86_64 and arm64.

```
bazelisk build package --config release_build --define=MOZCOT_INSTALLABLE=1 --macos_cpus=x86_64,arm64
open bazel-bin/mac/Mozc.pkg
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

Run the local checks from the repository root:

```
tools/check.zsh
```

It runs SwiftLint, buildifier, the Bazel tests that the change can affect, and
the pre-install check. Add `--all` to run every macOS test. See
[docs/mozcot_verification.md](mozcot_verification.md) for details.

The GitHub Actions workflows run only when started by hand, so run the checks
locally.

### Edit src/config.bzl

You can modify variables in `src/config.bzl` to fit your environment. Note: `~`
does not represent the home directory. The exact path should be specified.

Tips: the following command makes the specified file untracked by Git.

```
git update-index --assume-unchanged src/config.bzl
```

This command reverts the above change.

```
git update-index --no-assume-unchanged src/config.bzl
```

--------------------------------------------------------------------------------

## Build with GYP (deprecated):

⚠️ The GYP build is deprecated and no longer supported.

Please check the previous version for more information.
https://github.com/google/mozc/blob/3.33.6089/docs/build_mozc_in_osx.md#build-with-gyp-maintenance-mode
