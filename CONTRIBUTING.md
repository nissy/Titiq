# Contributing to Mozcot

Mozcot is maintained by one developer. This file describes how changes are
made. See [README.md](README.md) for the tools and the build.

## Workflow

1. Create a branch from `main`.
2. Make the change. Update a test or a scenario in
   `tools/mozcot_verify/scenarios/` in the same commit when the behaviour
   changes.
3. Run the local checks from the repository root and fix what they report:

   ```sh
   tools/check.zsh
   ```

   See [docs/mozcot_verification.md](docs/mozcot_verification.md).
4. Build the package, install it and use it in real apps. The checks do not
   cover real settings, differences between apps, or how typing feels.
5. Open a pull request against `main`. Write which checks you ran and their
   results, and anything you could not check.

A person merges pull requests. Automated tools and agents do not.

The GitHub Actions workflows start only by hand (`workflow_dispatch`). They do
not run on push or on pull requests, so the local checks are the ones that
count. Ask the maintainer before turning automatic triggers back on.

## Coding style

The code follows the upstream Mozc style, which is the
[Google Style Guide](https://google.github.io/styleguide/).

- C++ and Objective-C: Google style. The settings are in
  [.clang-format](.clang-format).
- Swift: SwiftLint 0.61.0 with `--strict`. `tools/check.zsh` runs it.
- Bazel files (`BUILD.bazel`, `*.bzl`, `MODULE.bazel`): buildifier 10.2.0.
  `tools/check.zsh` runs `buildifier --mode=diff -r .` in `src/`. To fix the
  formatting, run `buildifier -r .` in `src/`.

## License

Mozcot is distributed under the BSD 3-Clause License in [LICENSE](LICENSE),
which it inherits from Mozc. The dictionary data under `src/data/dictionary*`
has its own terms, also listed in [LICENSE](LICENSE). Third-party software,
models and generated dictionary data are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

By contributing, you agree that your contribution is distributed under the
same license. Start a new file written for Mozcot with this header, in the
comment syntax of its language:

```
Copyright <year> Mozcot contributors.
SPDX-License-Identifier: BSD-3-Clause
```
