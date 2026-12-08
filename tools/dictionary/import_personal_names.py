#!/usr/bin/env python3
"""Downloads the pinned personal names dictionary and unpacks it.

    import_personal_names.py [--skip-download]

The archive and the text go to
src/data/dictionary_koyasi/generated/personal_names/. With --skip-download
the archive that is already there is checked against the lock and unpacked.
"""
from __future__ import annotations

import argparse
import bz2
import os
from pathlib import Path
import re

import dictionary_common as common

common.ensure_python()

from pin_dictionary_inputs import read_lock, verify  # noqa: E402

REPOSITORY = "utuhiro78/mozcdic-ut-personal-names"
OUT_DIR = common.GENERATED_DIR / "personal_names"
ARCHIVE = OUT_DIR / "mozcdic-ut-personal-names.txt.bz2"
TEXT = OUT_DIR / "mozcdic-ut-personal-names.txt"


def unpack(archive: Path, text: Path) -> int:
    """Unpacks a bz2 archive and returns the size of the result."""
    text.write_bytes(bz2.decompress(archive.read_bytes()))
    return text.stat().st_size


def import_personal_names(skip_download: bool = False) -> None:
    spec = read_lock(common.LOCK_FILE)["personal_names"]
    revision = spec["revision"]
    if (spec["repository"] != REPOSITORY or
            not re.fullmatch("[0-9a-f]{40}", revision)):
        raise common.DictionaryError(
            "Invalid pinned personal-names repository or revision")
    url = (f"https://raw.githubusercontent.com/{REPOSITORY}/{revision}/"
           f"{spec['path']}")
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    if skip_download:
        print("Skipping download; verifying pinned archive.")
    else:
        print("Downloading SHA256-locked personal names dictionary...")
        print(f"  {url}")
        temporary = common.temporary_sibling(ARCHIVE)
        try:
            common.download(url, temporary)
            if not verify(temporary, spec):
                raise common.DictionaryError(
                    "Pinned personal names download differs from lock "
                    "(byte count or SHA256)")
            os.replace(temporary, ARCHIVE)
        finally:
            temporary.unlink(missing_ok=True)

    if not ARCHIVE.is_file():
        raise common.DictionaryError(f"bz2 file does not exist: {ARCHIVE}")
    if not verify(ARCHIVE, spec):
        raise common.DictionaryError(
            "Pinned personal names archive differs from lock; refusing to "
            "unpack")

    size = unpack(ARCHIVE, TEXT)
    print(f"wrote: {TEXT}")
    print(f"bytes: {size}")
    print("")
    print("Personal names dictionary is ready:")
    print(f"  {TEXT}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--skip-download", action="store_true")
    args = parser.parse_args()
    import_personal_names(skip_download=args.skip_download)
    return 0


if __name__ == "__main__":
    common.run_main(main)
