# How to build Mozcot on macOS

<!-- disableFinding(LINK_RELATIVE_G3DOC) -->

[![macOS](https://github.com/nissy/mozcot/actions/workflows/macos.yaml/badge.svg)](https://github.com/nissy/mozcot/actions/workflows/macos.yaml)

## Summary

If you are not sure what the following commands do, please check the
descriptions below and make sure the operations before running them.

```
git clone https://github.com/nissy/mozcot.git
cd mozcot/src
pwsh -File ../tools/dictionary/prepare_daily_dictionary.ps1

python3 build_tools/update_deps.py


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

💡 You can also download `Mozc.pkg` from GitHub Actions. Check
[Build with GitHub Actions](#build-with-github-actions) for details.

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

## Get the Code

You can download the Mozcot source code as follows:

```
git clone https://github.com/nissy/mozcot.git
cd mozcot/src
pwsh -File ../tools/dictionary/prepare_daily_dictionary.ps1
```

Hereafter you can do all the operations without changing directory.

### Check out additional build dependencies

```
python build_tools/update_deps.py
```

In this step, additional build dependencies will be downloaded.

*   [Ninja 1.11.0](https://github.com/ninja-build/ninja/releases/download/v1.11.0/ninja-mac.zip)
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

### Unit tests

```
bazelisk test ... --build_tests_only -c dbg
```

See [build Mozc in Docker](build_mozc_in_docker.md#unittests) for details.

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

## Build with GitHub Actions

The [macOS CI workflow](../.github/workflows/macos.yaml) builds development
packages. To build an installable Universal candidate with Zenz, use the
[installable candidate workflow](../.github/workflows/macos_zenz_installable_candidate.yml).
Published packages are available from [Mozcot Releases](https://github.com/nissy/mozcot/releases).

--------------------------------------------------------------------------------

## Build with GYP (deprecated):

⚠️ The GYP build is deprecated and no longer supported.

Please check the previous version for more information.
https://github.com/google/mozc/blob/3.33.6089/docs/build_mozc_in_osx.md#build-with-gyp-maintenance-mode
