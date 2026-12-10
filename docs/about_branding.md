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

### Internal names kept as Mozc

The following internal names stay Mozc. They are implementation details;
keeping them stable avoids breaking existing installs and keeps upstream Mozc
changes easy to take in.

- App bundle and install path: `/Library/Input Methods/Mozc.app`
- User profile directory: `~/Library/Application Support/Mozc`
- Bundle identifier prefix: `org.mozc.inputmethod.Japanese`
- Binary names, build targets, source namespaces, and other internal Mozc
  identifiers

### Copyright and attribution

User-facing copyright text may name the Mozcot authors while preserving Google
LLC attribution for Mozc-derived portions, for example:

`Copyright 2026 koyasi777. Portions Copyright 2010-2026 Google LLC.`

Credits and license files must continue to preserve upstream attribution.
