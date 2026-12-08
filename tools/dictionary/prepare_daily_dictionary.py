#!/usr/bin/env python3
"""Prepares the dictionary files that the build uses.

    prepare_daily_dictionary.py [--sample-lines N] [--skip-download]
                                [--bash-path PATH]

Downloads the pinned sources (merge-ut, nico/pixiv, personal names), turns
them into the daily profile, checks the result and points the build at it.
The files are generated, not committed: run this once after cloning, and
again to refresh them. With --skip-download the sources that are already
there are profiled again.

It needs Python 3.12 or later, and starts itself again with the first of
python3.12, python3 and python on PATH that is new enough when it was started
with an older one.
"""
from __future__ import annotations

import argparse
import subprocess
import sys

import dictionary_common as common

common.ensure_python()

from import_merge_ut import import_merge_ut  # noqa: E402
from import_nico_pixiv import import_nico_pixiv  # noqa: E402
from import_personal_names import import_personal_names  # noqa: E402
from use_merge_ut_profile import use_merge_ut_profile  # noqa: E402


def _step(title: str) -> None:
    print("")
    print(title, flush=True)


def _run_tool(script: str, *arguments: str) -> None:
    sys.stdout.flush()
    status = subprocess.call(
        [sys.executable, str(common.DICTIONARY_TOOLS / script), *arguments])
    if status != 0:
        raise common.DictionaryError(f"{script} failed.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--sample-lines", type=int, default=5000)
    parser.add_argument("--skip-download", action="store_true")
    parser.add_argument("--bash-path", default="")
    args = parser.parse_args()

    print(f"Repo root: {common.REPO_ROOT}")
    print(f"Python: {sys.executable}")

    if args.skip_download:
        _step("Skipping downloads.")
    else:
        _step("Step 1: Import merge-ut sample profile...")
        import_merge_ut("sample", args.sample_lines, args.bash_path)
        _step("Step 2: Import nico/pixiv dictionary...")
        import_nico_pixiv()
        _step("Step 2b: Import personal names dictionary...")
        import_personal_names()

    _step("Step 3: Generate merge-ut daily profile...")
    _run_tool("profile_merge_ut.py", "--profile", "daily")
    _step("Step 4: Convert nico/pixiv delta...")
    _run_tool("convert_nico_pixiv.py")
    _step("Step 4b: Profile personal names dictionary...")
    _run_tool("profile_personal_names.py")
    _step("Step 5: Check daily profile...")
    _run_tool("check_merge_ut_profile.py", "--profile", "daily")
    _step("Step 6: Generate syntax guard dictionary...")
    _run_tool("generate_syntax_guard_dictionary.py")
    _step("Step 7: Switch active profile to daily...")
    use_merge_ut_profile("daily")

    print("")
    print("Daily dictionary is ready.")
    print("")
    print("Next build commands:")
    print("  cd src")
    if sys.platform == "win32":
        print("  bazelisk build --config oss_windows --config release_build "
              "package")
        print("  python build_tools/open.py "
              "bazel-bin/win32/installer/Mozc64.msi")
    else:
        print("  bazelisk build package --config release_build "
              "--define=MOZCOT_INSTALLABLE=1")
    print("  cd ..")
    print("")
    print("The checked-in dictionary profile is daily.")
    print("Before committing unrelated work, keep the checked-in profile and "
          "check git status.")
    return 0


if __name__ == "__main__":
    common.run_main(main)
