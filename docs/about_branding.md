# About Branding

## Differences between Google Japanese Input and Mozc

Product Name            | Google Japanese Input                                                       | Mozc
:---------------------- | :-------------------------------------------------------------------------- | :---
Branding                | Google Japanese Input (Google 日本語入力), Gboard for Android                    | Mozc
Release Form            | Binary installer                                                            | Source code
License Agreement       | Available on the installation page                                          | 3-Clause BSD License (except for third-party code)
Target Platform         | Windows, macOS, Android (Gboard), ChromeOS                                  | Linux, Windows, macOS, Android (library)
Version String          | GoogleJapaneseInput                                                         | Mozc
Logo                    | Colorful                                                                    | Orange
Code Location           | Google internal                                                             | [GitHub](https://github.com/google/mozc)
System Dictionary       | Google internal                                                             | [OSS dictionary](https://github.com/google/mozc/blob/master/src/data/dictionary_oss/README.txt)
Collocation Data        | Google internal                                                             | [Placeholder only](https://github.com/google/mozc/blob/master/src/data/dictionary_oss/collocation.txt)
Reading Correction Data | Google internal                                                             | [Placeholder only](https://github.com/google/mozc/blob/master/src/data/dictionary_oss/reading_correction.tsv)
Suggestion Filter       | Google internal                                                             | [Placeholder only](https://github.com/google/mozc/blob/master/src/data/dictionary_oss/suggestion_filter.txt)
Quality Assurance       | stable channel: Yes, dev channel: best-effort                               | No
Crash Reporting         | ChromeOS: Integrated into the OS settings, Others: Opt-in, dev channel: Yes | No
User Metrics Reporting  | ChromeOS: Integrated into the OS settings, Others: Opt-in, dev channel: Yes | No
Google Update           | Yes                                                                         | No

## Titiq branding

Titiq is based on Mozc. The user-facing product name is Titiq.

### Names on macOS

On macOS Titiq uses names of its own, so that it can be installed next to
Mozc, Mozkey and Google Japanese Input. They are set in one place,
`src/config.bzl`, and everything else is made from them:

- `MACOS_PRODUCT_NAME` (`Titiq`): `/Library/Input Methods/Titiq.app`, its
  helpers (`TitiqConverter`, `TitiqRenderer`, `TitiqTool`, ...),
  `/Applications/Titiq`, and the profile, log and cache folders
  (`~/Library/Application Support/Titiq` and so on).
- `MACOS_BUNDLE_ID_PREFIX` (`io.github.nissy.inputmethod.Titiq`): the bundle
  and input source IDs, the launchd jobs and their Mach services.
- `MACOS_PKG_ID` (`io.github.nissy.pkg.Titiq`): the package receipt.

The Zenz scorer is `titiq_zenz_scorer`. `src/mac/check_package_names.py`
checks that a built package has none of Mozc's or Mozkey's names.
It also checks paths, links and file contents for unexpanded installer
placeholders. Mach-O function offsets can spell short tokens by chance,
so the executable check matches the tokens used in the installer rules.
Run `python3 -I src/mac/check_package_names_test.py` to test both checks.

### Internal names kept as Mozc

Build targets, source namespaces and other internal Mozc identifiers stay
Mozc. They are not installed under these names, and keeping them keeps
upstream Mozc changes easy to take in.

### Copyright and attribution

Titiq is based on Mozkey (koyasi777), which is based on Mozc. User-facing
copyright text names the Titiq authors and keeps the attribution of Mozkey and
of Google LLC for the Mozc-derived portions, for example:

`© 2026 Titiq contributors. Based on Mozkey by koyasi777 and Mozc. Portions © 2010–2026 Google LLC.`

Credits and license files must continue to preserve upstream attribution.
