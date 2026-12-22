# Contributing to Titiq

Titiq is maintained by one developer. This file describes how changes are
made. See [the macOS build instructions](docs/build_mozc_in_osx.md) for setup.

## Workflow

Check the [documentation rules](docs/titiq_quality.md#ドキュメントの運用)
before using a document as the basis for a change. Include affected
documents in the same pull request, or explain why they still apply.
Use the [project plan](https://github.com/nissy/Titiq/issues/124) to find the
current milestone. Branch from the latest `origin/main` in a dedicated worktree.
Agree on scope and [design constraints](docs/titiq_design_principles.md) first.
For a behavior change, include a test or scenario in the same commit.

Follow the [PR checks](docs/titiq_verification.md#pull-request-checklist)
and [independent review procedure](docs/titiq_quality.md#監査と完了判定).
Use the [PR template](.github/pull_request_template.md) to report the revision,
evidence, unresolved items and rollback plan. A person decides and performs
the merge. Group [installed-package checks](docs/titiq_verification.md#what-only-the-vm-or-real-use-answers)
at milestones. The user makes the final check in real apps.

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
