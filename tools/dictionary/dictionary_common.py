"""Shared helpers of the dictionary preparation scripts.

This file and the scripts that call ensure_python() must stay parseable by
the Python 3.9 that macOS ships as /usr/bin/python3: ensure_python() is what
moves the run to a newer Python.
"""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.request

REPO_ROOT = Path(__file__).resolve().parents[2]
DICTIONARY_TOOLS = Path(__file__).resolve().parent
LOCK_FILE = DICTIONARY_TOOLS / "locks" / "daily_sources.json"
GENERATED_DIR = REPO_ROOT / "src" / "data" / "dictionary_koyasi" / "generated"

MINIMUM_PYTHON = (3, 12)
_PYTHON_NAMES = ("python3.12", "python3", "python")
_USER_AGENT = "Mozcot-dictionary-reproducibility/1.0"


class DictionaryError(RuntimeError):
    """A step of the dictionary preparation failed; the message says why."""


def _is_new_enough(python: str) -> bool:
    probe = "import sys; sys.exit(0 if sys.version_info >= %r else 1)" % (
        MINIMUM_PYTHON,)
    try:
        return subprocess.call(
            [python, "-c", probe],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0
    except OSError:
        return False


def find_python() -> str:
    """Returns the first python3.12, python3 or python on PATH that is new
    enough.

    macOS has no `python` and its python3 can be older. On Windows, a
    python3 that is only the Microsoft Store launcher fails the probe.
    """
    suffixes = [""]
    if os.name == "nt":
        suffixes = os.environ.get("PATHEXT", ".EXE").split(os.pathsep)
    directories = os.environ.get("PATH", "").split(os.pathsep)
    for name in _PYTHON_NAMES:
        for directory in directories:
            for suffix in suffixes:
                candidate = os.path.join(directory, name + suffix)
                if os.path.isfile(candidate) and _is_new_enough(candidate):
                    return candidate
    raise DictionaryError(
        "Python %d.%d or later was not found (tried %s on PATH)."
        % (MINIMUM_PYTHON + (", ".join(_PYTHON_NAMES),)))


def ensure_python() -> None:
    """Runs the calling script again with a new enough Python if this one is
    too old, and exits with its status."""
    if sys.version_info >= MINIMUM_PYTHON:
        return
    try:
        python = find_python()
    except DictionaryError as error:
        print("error: %s" % error, file=sys.stderr)
        raise SystemExit(1)
    raise SystemExit(subprocess.call([python] + sys.argv))


def run_main(main) -> None:
    """Runs a script's main() and turns its errors into one line and exit
    status 1."""
    # Line by line, so that this output and the output of the tools it runs
    # stay in order when both go to a file.
    sys.stdout.reconfigure(line_buffering=True)
    try:
        raise SystemExit(main())
    except (RuntimeError, ValueError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(1)


def sha256_of(path: Path) -> str:
    """Returns the SHA-256 of a file in lower-case hex."""
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def count_lines(path: Path) -> int:
    """Counts the lines of a UTF-8 file that are not empty.

    Empty lines are left out because the manifests have always recorded the
    count this way.
    """
    with path.open(encoding="utf-8-sig") as f:
        return sum(1 for line in f if line.rstrip("\r\n"))


def read_head(path: Path, lines: int) -> list[str]:
    """Returns up to `lines` first lines of a UTF-8 file, without line ends."""
    head = []
    with path.open(encoding="utf-8-sig") as f:
        for line in f:
            if len(head) >= lines:
                break
            head.append(line.rstrip("\r\n"))
    return head


def temporary_sibling(path: Path) -> Path:
    """Creates an empty temporary file next to `path` and returns it."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
            dir=path.parent, prefix=path.name + ".", suffix=".tmp",
            delete=False) as f:
        return Path(f.name)


def download(url: str, destination: Path) -> None:
    """Downloads `url` to `destination`, replacing it."""
    request = urllib.request.Request(url, headers={"User-Agent": _USER_AGENT})
    with urllib.request.urlopen(request, timeout=60) as response, \
            destination.open("wb") as output:
        for block in iter(lambda: response.read(1024 * 1024), b""):
            output.write(block)


def utc_now() -> str:
    """Returns the time now in UTC, in the form the manifests use."""
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f0Z")


def write_json(path: Path, data: dict) -> None:
    """Writes a manifest as UTF-8 JSON without a BOM."""
    text = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    path.write_bytes(text.encode("utf-8"))
