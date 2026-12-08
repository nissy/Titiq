#!/usr/bin/env python3
"""Points the build at one of the merge-ut dictionary profiles.

    use_merge_ut_profile.py [--profile sample|daily|rich|max]

Rewrites the merge-ut target in src/data/dictionary_oss/BUILD.bazel, after
checking that the files the profile needs were generated.
"""
from __future__ import annotations

import argparse

import dictionary_common as common

common.ensure_python()

DICTIONARY_OSS_BUILD = (
    common.REPO_ROOT / "src" / "data" / "dictionary_oss" / "BUILD.bazel")
KOYASI_DIR = common.REPO_ROOT / "src" / "data" / "dictionary_koyasi"
KOYASI_BUILD = KOYASI_DIR / "BUILD.bazel"
PROFILED_DIR = common.GENERATED_DIR / "profiled"

PROFILE_TARGETS = {
    "sample": "//data/dictionary_koyasi:mozcdic_ut_sample",
    "daily": "//data/dictionary_koyasi:mozcdic_ut_daily_local",
    "rich": "//data/dictionary_koyasi:mozcdic_ut_rich_local",
    "max": "//data/dictionary_koyasi:mozcdic_ut_max_local",
}
REQUIRED_FILES = {
    "sample": KOYASI_DIR / "sample" / "mozcdic-ut-sample.txt",
    "daily": PROFILED_DIR / "mozcdic-ut-daily.txt",
    "rich": PROFILED_DIR / "mozcdic-ut-rich.txt",
    "max": PROFILED_DIR / "mozcdic-ut-max.txt",
}
ADDITIONAL_REQUIRED_FILES = {
    "daily": [
        PROFILED_DIR / "dic-nico-pixiv-delta.txt",
        PROFILED_DIR / "koyasi-syntax-guard.txt",
        PROFILED_DIR / "mozcdic-ut-personal-names-daily.txt",
    ],
}


def switch_target(content: str, target: str) -> str:
    """Returns BUILD.bazel text with the merge-ut target replaced by `target`.
    """
    matched = False
    for known in PROFILE_TARGETS.values():
        quoted = f'"{known}"'
        if quoted in content:
            content = content.replace(quoted, f'"{target}"')
            matched = True
    if not matched:
        raise common.DictionaryError(
            "No known merge-ut dictionary target was found in "
            f"{DICTIONARY_OSS_BUILD}")
    return content


def _check_required_files(profile: str) -> None:
    additional = ADDITIONAL_REQUIRED_FILES.get(profile, [])
    if additional:
        print("Additional required files:")
        for path in additional:
            print(f"  {path}")
    for path in additional:
        if not path.exists():
            print("")
            print("Additional required dictionary file does not exist:")
            print(f"  {path}")
            print("")
            print("Generate all daily auxiliary dictionary files with:")
            print("  python3 tools/dictionary/prepare_daily_dictionary.py")
            print("")
            print("If downloads already exist, run:")
            print("  python3 tools/dictionary/prepare_daily_dictionary.py "
                  "--skip-download")
            raise common.DictionaryError(
                f"Cannot switch to profile '{profile}' because an additional "
                "dictionary file is missing.")

    required = REQUIRED_FILES[profile]
    if not required.exists():
        print("")
        print("Required dictionary file does not exist:")
        print(f"  {required}")
        print("")
        if profile != "sample":
            print("Generate it with:")
            print("  python3 tools/dictionary/import_merge_ut.py "
                  f"--profile {'sample' if profile == 'daily' else profile} "
                  "--sample-lines 5000")
            print("  python3 tools/dictionary/profile_merge_ut.py "
                  f"--profile {profile}")
        raise common.DictionaryError(
            f"Cannot switch to profile '{profile}' because the required "
            "dictionary file is missing.")


def use_merge_ut_profile(profile: str) -> None:
    target = PROFILE_TARGETS[profile]
    print(f"Repo root: {common.REPO_ROOT}")
    print(f"Profile:   {profile}")
    print(f"Target:    {target}")
    print(f"Required:  {REQUIRED_FILES[profile]}")

    for build in (DICTIONARY_OSS_BUILD, KOYASI_BUILD):
        if not build.exists():
            raise common.DictionaryError(f"BUILD.bazel was not found: {build}")
    _check_required_files(profile)

    # Bytes in and out, so that the line ends of the file stay as they are.
    content = DICTIONARY_OSS_BUILD.read_bytes().decode("utf-8-sig")
    content = switch_target(content, target)
    DICTIONARY_OSS_BUILD.write_bytes(content.encode("utf-8"))

    print("")
    print("Updated:")
    print(f"  {DICTIONARY_OSS_BUILD}")
    print("")
    print("Current merge-ut profile target:")
    for number, line in enumerate(content.splitlines(), start=1):
        if "mozcdic_ut_" in line:
            print(f"{DICTIONARY_OSS_BUILD}:{number}:{line}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--profile", choices=sorted(PROFILE_TARGETS), default="sample")
    args = parser.parse_args()
    use_merge_ut_profile(args.profile)
    return 0


if __name__ == "__main__":
    common.run_main(main)
