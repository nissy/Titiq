#!/usr/bin/env python3
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause.
"""Read a reviewed Swift verifier entry receipt; never launch a candidate."""
import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import platform
import re
import stat
import struct
import subprocess
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate receipt field")
        result[key] = value
    return result


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


class PinMismatch(RuntimeError):
    """A previously reviewed executable can no longer be used."""


def pin_file(path, expected_sha):
    p = Path(path)
    try:
        if (not p.is_absolute() or p.resolve(strict=True) != p or not p.is_file() or
                not digest_value(expected_sha) or sha256(p) != expected_sha):
            raise PinMismatch("verified file changed before use")
    except OSError as failure:
        raise PinMismatch("verified file unavailable before use") from failure


def check_macho_role(executable, role):
    # Darwin SDK mach-o/loader.h: MH_MAGIC_64, MH_EXECUTE. This verifier
    # supports native thin artifacts only; universal/foreign output is HOLD.
    size = executable.stat().st_size
    with executable.open("rb") as stream:
        header = stream.read(32)
    require(len(header) == 32, "short Mach-O header")
    magic, cpu, _, kind, count, commands_size, _, _ = struct.unpack("<8I", header)
    native_cpu = {"arm64": 0x0100000C, "x86_64": 0x01000007}.get(platform.machine())
    require(magic == 0xFEEDFACF and cpu == native_cpu and kind == 2 and
            0 < count <= commands_size // 8 and 32 + commands_size <= size,
            "not the native executable Mach-O")
    # Ask nm for *defined* symbols in the real Mach-O, not strings embedded in
    # a script or receipt. Missing/stripped evidence is not accepted.
    symbols = subprocess.check_output(
        ["/usr/bin/nm", "-j", "-U", str(executable)], stderr=subprocess.DEVNULL, timeout=20
    ).splitlines()
    swift = b"_OBJC_CLASS_$_TQSwiftInputController" in symbols
    old = b"_OBJC_CLASS_$_MozcImkInputController" in symbols
    session = any(b"SessionHandlerInterpreter" in name for name in symbols)
    scorer = all(any(part in name for name in symbols)
                 for part in (b"PosixZenzScorerServer", b"LlamaVerifier"))
    if role == "editor":
        require(swift and not old and b"_TQSwiftVerifierScorerPreSpawnSHA256" in symbols,
                "editor role or staged scorer launch check not linked")
    elif role == "session":
        require(session and not (swift or old or scorer), "session interpreter role missing")
    else:
        require(role == "scorer" and scorer and not (swift or old or session), "scorer role missing")
    with executable.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as binary:
        require(binary.find(b"TITIQ_VERIFY_ZENZ_SLOT\0") >= 0, "isolated verifier build marker missing")


def digest_value(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value)


def read_receipt(path, expected_sha):
    require(digest_value(expected_sha), "no independently pinned receipt SHA")
    require(not path.is_symlink() and path.is_file(), "missing regular entry receipt")
    with path.open("rb") as stream:
        data = stream.read(16385)
    require(len(data) <= 16384 and hashlib.sha256(data).hexdigest() == expected_sha,
            "entry receipt SHA mismatch")
    result = json.loads(data, object_pairs_hook=unique)
    require(isinstance(result, dict), "invalid entry receipt")
    return result


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], timeout=10).strip()


def checked_executable(root, leaf, expected_sha, role):
    require(digest_value(expected_sha), "missing executable SHA")
    executable = (root / "verify-bin" / leaf).resolve(strict=True)
    info = executable.stat()
    require(executable.is_relative_to(root) and stat.S_ISREG(info.st_mode) and
            info.st_uid == os.geteuid() and info.st_mode & 0o022 == 0 and
            os.access(executable, os.X_OK), "executor not in the owned verifier output")
    pin_file(executable, expected_sha)
    check_macho_role(executable, role)
    require(not any(c in str(executable) for c in "\t\r\n"), "unsupported executable path")
    return executable


def verify(repo, output, receipt, expected_receipt_sha):
    root = output.resolve(strict=True)
    status = root.stat()
    require(stat.S_ISDIR(status.st_mode) and status.st_uid == os.geteuid() and
            stat.S_IMODE(status.st_mode) == 0o700, "candidate output must be an owned 0700 directory")
    data = read_receipt(receipt, expected_receipt_sha)
    require(data.keys() == {"schema", "commit", "tree", "editor_sha256", "session_sha256",
                           "scorer_sha256", "controller_closure_sha256",
                           "product_binary_sha256", "observation_sha256", "model_sha256"}, "wrong receipt fields")
    require(data["schema"] == "titiq-swift-verify-entry/v1", "unsupported entry receipt")
    require(git(repo, "status", "--porcelain", "--untracked-files=all") == b"",
            "candidate checkout is not clean")
    require(data["commit"] == git(repo, "rev-parse", "HEAD").decode() and
            data["tree"] == git(repo, "rev-parse", "HEAD^{tree}").decode(), "candidate version mismatch")
    fixtures = repo / "tools" / "titiq_verify" / "scenarios"
    for name, expected in (
        ("session.json", "1f59f75d9c7d579011254dc6c8cf0124c55fbc732245adba140c4150d37fff0b"),
        ("editor.json", "23de4f448d180a8d9dd424fbda3d4af8ffa3fa9b7198a6fffbfb572bfd5d1fc2"),
    ):
        require(sha256(fixtures / name) == expected, "legacy fixture bytes changed")
    launch_binding = []
    for role, leaf in (
        ("editor", "mac/swift_live_editor_qa"),
        ("session", "session/session_handler_main"),
        ("scorer", "zenz_scorer/titiq_zenz_scorer"),
    ):
        expected = data[f"{role}_sha256"]
        launch_binding.extend((str(checked_executable(root, leaf, expected, role)), expected))
    model = data["model_sha256"]
    require(model is None or digest_value(model), "invalid isolated model SHA")
    for field in ("controller_closure_sha256", "product_binary_sha256"):
        require(digest_value(data[field]), "missing reviewed product linkage")
    # The observed trace is separate from the audited build/role bindings.
    probe = read_receipt(receipt.with_name("swift-entry-observation.json"), data["observation_sha256"])
    require(isinstance(probe, dict) and probe.keys() == {
        "entry", "editor_sha256", "controller_closure_sha256", "legacy_fallback",
        "event", "reply_event", "observation_event", "sent_session", "reply_session",
        "initial_field", "written_field", "send_count", "reply_count", "mark_writes", "commit_insertions",
    }, "missing first-entry observation fields")
    for field in ("event", "reply_event", "observation_event", "sent_session",
                  "reply_session", "initial_field", "written_field"):
        require(isinstance(probe[field], str) and re.fullmatch("[a-zA-Z0-9_-]{1,64}", probe[field]),
                "missing observed event/session/field token")
    require(probe["entry"] == "TQSwiftInputController.handleEvent" and
            probe["editor_sha256"] == data["editor_sha256"] and
            probe["controller_closure_sha256"] == data["controller_closure_sha256"] and
            probe["legacy_fallback"] is False and
            probe["event"] == probe["reply_event"] == probe["observation_event"] and
            probe["sent_session"] == probe["reply_session"] and
            probe["initial_field"] == probe["written_field"] and
            all(type(probe[k]) is int and probe[k] == 1 for k in ("send_count", "reply_count", "mark_writes")) and
            type(probe["commit_insertions"]) is int and probe["commit_insertions"] == 0,
            "entry did not traverse the current Swift controller/Session/field")
    return "\t".join((*launch_binding, model or "-"))


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--check-pin":
        try:
            pin_file(sys.argv[2], sys.argv[3])
        except PinMismatch:
            print("HOLD_ENTRY: verified file changed before use", file=sys.stderr)
            return 3
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--receipt", required=True, type=Path)
    parser.add_argument("--receipt-sha", required=True)
    args = parser.parse_args()
    try:
        print(verify(args.repo, args.output, args.receipt, args.receipt_sha))
    except (OSError, ValueError, PinMismatch, subprocess.SubprocessError):
        # Failure reports never print a path, Event payload or private receipt.
        print("HOLD_ENTRY: candidate version, executables, or Swift entry observation unverified", file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
