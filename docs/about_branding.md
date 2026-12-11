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

## Mozcot branding

Mozcot is based on Mozc. The user-facing product name is Mozcot.

### Names on macOS

On macOS Mozcot uses names of its own, so that it can be installed next to
Mozc, Mozkey and Google Japanese Input. They are set in one place,
`src/config.bzl`, and everything else is made from them:

- `MACOS_PRODUCT_NAME` (`Mozcot`): `/Library/Input Methods/Mozcot.app`, its
  helpers (`MozcotConverter`, `MozcotRenderer`, `MozcotTool`, ...),
  `/Applications/Mozcot`, and the profile, log and cache folders
  (`~/Library/Application Support/Mozcot` and so on).
- `MACOS_BUNDLE_ID_PREFIX` (`io.github.nissy.inputmethod.Mozcot`): the bundle
  and input source IDs, the launchd jobs and their Mach services.
- `MACOS_PKG_ID` (`io.github.nissy.pkg.Mozcot`): the package receipt.

The Zenz scorer is `mozcot_zenz_scorer`. `src/mac/check_package_names.py`
checks that a built package has none of Mozc's or Mozkey's names.

### Internal names kept as Mozc

Build targets, source namespaces and other internal Mozc identifiers stay
Mozc. They are not installed under these names, and keeping them keeps
upstream Mozc changes easy to take in.

### Copyright and attribution

User-facing copyright text may name the Mozcot authors while preserving Google
LLC attribution for Mozc-derived portions, for example:

`Copyright 2026 koyasi777. Portions Copyright 2010-2026 Google LLC.`

Credits and license files must continue to preserve upstream attribution.
