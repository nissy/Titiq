#!/usr/bin/env python3
"""Downloads the pinned nico/pixiv dictionary and checks it against the lock.

    import_nico_pixiv.py

The file goes to src/data/dictionary_koyasi/generated/nico_pixiv/, with a
manifest of where it came from. An earlier download is replaced only after
the new one passed every check.
"""
from __future__ import annotations

import os
from pathlib import Path
import re

import dictionary_common as common

common.ensure_python()

from pin_dictionary_inputs import read_lock  # noqa: E402

REPOSITORY = "Niccori250k/dic-nico-intersection-pixiv"
SOURCE = "Niccori250k"
OUT_DIR = common.GENERATED_DIR / "nico_pixiv"
OUT_FILE = OUT_DIR / "dic-nico-intersection-pixiv-google.txt"
MANIFEST = OUT_DIR / "dic-nico-intersection-pixiv-source.json"
HEADER_LINE = "# name: dic-nico-intersection-pixiv"


def check_download(path: Path, spec: dict) -> tuple[int, str, int]:
    """Checks a downloaded file and returns its size, SHA-256 and line count.
    """
    size = path.stat().st_size
    if size < 5000000:
        raise common.DictionaryError(
            f"Unexpectedly small nico/pixiv dictionary: {size} bytes")
    if size != spec["bytes"]:
        raise common.DictionaryError(
            "Nico/Pixiv pinned byte count mismatch: "
            f"expected {spec['bytes']} got {size}")
    # Reject truncated or unrecognized content before replacing the last
    # known good data.
    if HEADER_LINE not in common.read_head(path, 8):
        raise common.DictionaryError(
            "Downloaded file does not look like dic-nico-intersection-pixiv.")
    actual = common.sha256_of(path).upper()
    expected = spec["sha256"].upper()
    if actual != expected:
        raise common.DictionaryError(
            f"Nico/Pixiv pinned SHA256 mismatch: expected {expected} "
            f"got {actual}")
    lines = common.count_lines(path)
    if lines < 80000 or lines > 250000:
        raise common.DictionaryError(
            f"Unexpected dictionary line count: {lines}")
    return size, actual, lines


def import_nico_pixiv() -> None:
    # Daily builds must never resolve a moving branch.
    spec = read_lock(common.LOCK_FILE)["nico_pixiv"]
    revision = spec["revision"]
    if (spec["repository"] != REPOSITORY or
            not re.fullmatch("[0-9a-f]{40}", revision)):
        raise common.DictionaryError(
            "Invalid pinned Nico/Pixiv repository or revision")
    url = (f"https://raw.githubusercontent.com/{REPOSITORY}/{revision}/"
           f"{spec['path']}")

    print(f"Source: {SOURCE}")
    print("Upstream: SHA256-locked commit")
    print(f"Resolved revision: {revision}")
    print(f"Downloading: {url}")
    print(f"Output: {OUT_FILE}")

    temporary = common.temporary_sibling(OUT_FILE)
    try:
        common.download(url, temporary)
        size, sha256, lines = check_download(temporary, spec)
        os.replace(temporary, OUT_FILE)
    finally:
        temporary.unlink(missing_ok=True)

    # Record the revision and hash for build traceability. This file is under
    # the Git-ignored generated directory.
    common.write_json(MANIFEST, {
        "source": SOURCE,
        "repository": REPOSITORY,
        "upstream_ref": revision,
        "resolved_revision": revision,
        "download_url": url,
        "sha256": sha256,
        "bytes": size,
        "lines": lines,
        "retrieved_at_utc": common.utc_now(),
    })

    print("")
    print("Downloaded and checked:")
    print(f"  lines: {lines}")
    print(f"  bytes: {size}")
    print(f"  sha256: {sha256}")
    print(f"  revision: {revision}")
    print(f"  source-manifest: {MANIFEST}")


def main() -> int:
    import_nico_pixiv()
    return 0


if __name__ == "__main__":
    common.run_main(main)
