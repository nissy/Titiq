# Contributing to Titiq

Titiq is maintained by one developer. This file describes how changes are
made. See [README.md](README.md) for the tools and the build.

## Workflow

Check the [documentation rules](docs/titiq_quality.md#ドキュメントの運用)
before using a document as the basis for a change. Include affected
documents in the same pull request, or explain why they still apply.
For the phase 2 refactoring, follow the integration branch and review
steps in [the project plan](https://github.com/nissy/Titiq/issues/124).
The default workflow follows.

1. Create a branch from `main`.
2. Make the change. Update a test or a scenario in
   `tools/titiq_verify/scenarios/` in the same commit when the behaviour
   changes.
3. First read the [safety and isolation instructions](docs/titiq_verification.md#run-it)
   for the revision under test. Use temporary profiles. When a full run
   is safe, run the local checks from the repository root.

   ```sh
   tools/check.zsh
   ```

   Fix failures and record any checks that could not run.
4. For a product build, check the package in a [disposable Mac VM](docs/titiq_vm.md).
   The user installs it for the final check in real apps with their own
   settings and assesses how typing feels.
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

Titiq is distributed under the BSD 3-Clause License in [LICENSE](LICENSE),
which it inherits from Mozc. The dictionary data under `src/data/dictionary*`
has its own terms, also listed in [LICENSE](LICENSE). Third-party software,
models and generated dictionary data are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

By contributing, you agree that your contribution is distributed under the
same license. Start a new file written for Titiq with this header, in the
comment syntax of its language:

```
Copyright <year> Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
```
