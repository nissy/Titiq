#!/usr/bin/env python3
"""Mozcot Zenz runtime pin synchronization and fail-closed integrity checks.

No network access, Git writes, installer changes, or execution of binaries.
Only `sync --write` edits approved text consumers; binaries and historical
installer-baseline pins are NEVER rewritten.
"""
from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import pathlib
import re
import sys
from dataclasses import dataclass

ROOT = pathlib.Path(__file__).resolve().parents[2]
LOCK = "src/zenz_runtime/llama_runtime.lock.json"
SHA = re.compile(r"^[0-9a-fA-F]{64}$")
COMMIT = re.compile(r"^[0-9a-fA-F]{40}$")


class LockError(ValueError):
    pass


def require(ok: bool, message: str) -> None:
    if not ok:
        raise LockError(message)


def read_lock(root: pathlib.Path) -> dict:
    filename = root / LOCK
    data = json.loads(filename.read_text(encoding="utf-8-sig"))
    require(type(data) is dict and data.get("schema_version") == 1,
            "unsupported lock schema_version")
    u = data["macos"]["upstream"]
    require(u["repository"] == "https://github.com/ggml-org/llama.cpp.git",
            "macos upstream repository mismatch")
    require(bool(u["tag"]) and bool(COMMIT.fullmatch(u["commit"])),
            "macos invalid source tag/commit")
    require(bool(SHA.fullmatch(data["macos"]["patched_vocab_sha256"])),
            "macos.patched_vocab_sha256 invalid")
    require(bool(SHA.fullmatch(data["macos"]["source_archive_sha256"])),
            "invalid macOS source archive hash")
    for name, p in data["patches"].items():
        require(bool(SHA.fullmatch(p["sha256"])), f"invalid patch hash: {name}")
        require(p["file"].startswith("src/mac/installer/zenz_runtime/patches/"),
                "patch path outside allowlist")
    model = data["model"]
    require(bool(SHA.fullmatch(model["sha256"])), "model hash invalid")
    require(bool(COMMIT.fullmatch(model["revision"])), "model revision invalid")
    return data


def sha256_file(path: pathlib.Path) -> str:
    require(path.is_file(), f"missing file: {path}")
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest().upper()


def validate_assets(root: pathlib.Path, data: dict) -> list[str]:
    out = []
    # The model is not tracked in Git: stage_model.zsh and the release
    # package verifier check it against the locked hash (see rules()).
    for key, asset in data["patches"].items():
        h = sha256_file(root / asset["file"])
        require(h == asset["sha256"].upper(), f"{key} SHA256 mismatch: {h}")
        out.append(f"{key}: {h}")
    return out


@dataclass(frozen=True)
class Rule:
    path: str
    label: str
    pattern: str
    value: str
    count: int = 1
    # Pattern must have prefix/value/suffix named groups.  Each rule is exact
    # count and only the `value` group may be rewritten.


def assignment(path: str, name: str, value: str, quoted: bool = True,
               count: int = 1) -> Rule:
    tail = r'(?P<suffix>")' if quoted else r'(?P<suffix>\s*$)'
    pat = rf'(?P<prefix>^[ \t]*{re.escape(name)}[ \t]*=[ \t]*' + (r'"' if quoted else '') + r')' + r'(?P<value>[^"\r\n]+)' + tail
    return Rule(path, name, pat, value, count)


def markdown(path: str, label: str, prefix: str, value: str, value_re: str = r'[^\r\n`]+') -> Rule:
    pat = rf'(?P<prefix>^{re.escape(prefix)})(?P<value>{value_re})(?P<suffix>[ \t]*$)'
    return Rule(path, label, pat, value)


def rules(data: dict) -> list[Rule]:
    m, p, model = data["macos"], data["patches"], data["model"]
    r: list[Rule] = []
    mt, mc = m["upstream"]["tag"], m["upstream"]["commit"]
    mp, mv = p["tokenizer"]["sha256"], m["patched_vocab_sha256"]
    mac = "src/mac/installer/zenz_runtime/"
    # macOS builds llama.cpp with Bazel into the scorer (MODULE.bazel).
    module = "src/MODULE.bazel"
    r.append(assignment(module, "LLAMA_CPP_COMMIT", mc))
    r.append(Rule(module, "macOS Bazel llama.cpp archive SHA",
                  r'(?P<prefix>^http_archive\(\r?\n[ \t]*name = "llama_cpp",(?:\r?\n[^\r\n]*)*?\r?\n[ \t]*sha256 = ")'
                  r'(?P<value>[0-9a-fA-F]{64})(?P<suffix>",)',
                  m["source_archive_sha256"]))
    stage = mac + "stage_model.zsh"
    for var, v in [
        ("MODEL_REPOSITORY", model["repository"]), ("MODEL_REVISION", model["revision"]),
        ("MODEL_REMOTE_FILE", model["remote_file"]), ("MODEL_OUTPUT_FILE", model["file"]),
        ("MODEL_SHA256", model["sha256"].lower()),
    ]:
        r.append(assignment(stage, var, v))
    r.append(assignment(mac + "verify_release_package.zsh", "EXPECTED_MODEL_SHA",
                        model["sha256"].lower()))
    # The macOS README is documentation only; do not rewrite the full content
    # automatically.  Require pinned source identity to match, however.
    mr = mac + "README.md"
    r.append(Rule(mr, "macOS README source pin",
                  r'(?P<prefix>^Tag:\r?\n)(?P<value>[^\r\n]+)(?P<suffix>\r?\n\r?\nCommit:)', mt))
    r.append(Rule(mr, "macOS README commit pin",
                  r'(?P<prefix>^Commit:\r?\n)(?P<value>[0-9a-fA-F]{40})(?P<suffix>\r?\n```)', mc))
    r.append(Rule(mr, "macOS README tokenizer SHA",
                  r'(?P<prefix>^patches/llama-vocab-gpt2-small-japanese-char\.patch\r?\nSHA-256:\r?\n)(?P<value>[0-9a-fA-F]{64})(?P<suffix>\r?\n```)', mp.lower()))
    r.append(Rule(mr, "macOS README patched vocab SHA",
                  r'(?P<prefix>^The patched `src/llama-vocab.cpp` identity is:\r?\n\r?\n```text\r?\n)(?P<value>[0-9a-fA-F]{64})(?P<suffix>\r?\n```)', mv))
    return r


def apply_rules(content: str, group: list[Rule], write: bool) -> tuple[str, list[str]]:
    errors = []
    for rule in group:
        rx = re.compile(rule.pattern, re.MULTILINE)
        matches = list(rx.finditer(content))
        if len(matches) != rule.count:
            errors.append(f"{rule.path} {rule.label}: expected {rule.count} matches, got {len(matches)}")
            continue
        for match in matches:
            got = match.group("value")
            if got != rule.value:
                errors.append(f"{rule.path} {rule.label}: stale {got!r}, lock has {rule.value!r}")
        if write and any(m.group("value") != rule.value for m in matches):
            # Replace from right to left, so match offsets remain valid.
            for match in reversed(matches):
                content = content[:match.start("value")] + rule.value + content[match.end("value"):]
    return content, errors


def validate_consumers(root: pathlib.Path, data: dict, write: bool) -> tuple[list[str], dict]:
    groups: dict[str, list[Rule]] = {}
    for rule in rules(data):
        groups.setdefault(rule.path, []).append(rule)
    errors: list[str] = []
    changes: dict[pathlib.Path, tuple[bytes, bytes]] = {}
    for relative, rule_list in groups.items():
        path = root / relative
        require(path.is_file(), f"missing consumer: {relative}")
        before = path.read_bytes()
        require(not before.startswith(b"\xff\xfe"), f"unsupported UTF-16 consumer: {relative}")
        require(b"\x00" not in before, f"binary consumer forbidden: {relative}")
        text = before.decode("utf-8-sig")
        after, issues = apply_rules(text, rule_list, write)
        if write:
            # Rule-count mismatch is a hard failure, never update a partial set.
            structure = [e for e in issues if "expected " in e and "matches" in e]
            errors.extend(structure)
        else:
            errors.extend(issues)
        new_bytes = (b"\xef\xbb\xbf" if before.startswith(b"\xef\xbb\xbf") else b"") + after.encode("utf-8")
        if write and new_bytes != before:
            changes[path] = (before, new_bytes)
    return errors, changes


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("action", choices=("check", "sync"))
    ap.add_argument("--repo", type=pathlib.Path, default=ROOT)
    ap.add_argument("--write", action="store_true", help="sync only: apply pinned-text changes")
    ap.add_argument("--diff", action="store_true", help="show sync diff; without --write files remain untouched")
    ns = ap.parse_args(argv)
    require(not ns.write or ns.action == "sync", "--write valid only with sync")
    root = ns.repo.resolve()
    data = read_lock(root)
    print("===== MOZCOT ZENZ RUNTIME LOCK =====")
    print(f"Action={ns.action} Write={ns.write} Schema={data['schema_version']}")
    print("macOSPin=" + data["macos"]["upstream"]["tag"] + "@" + data["macos"]["upstream"]["commit"])
    # Refuse writes unless all referenced assets match the *new* lock.
    # During a future upgrade: replace tested candidate binaries, then update lock,
    # then sync.  No automatic download or unvalidated hash adoption.
    assets = validate_assets(root, data)
    for row in assets:
        print("Verified=" + row)
    problems, changes = validate_consumers(root, data, ns.action == "sync")
    if problems:
        for issue in problems:
            print("DRIFT=" + issue, file=sys.stderr)
        if ns.action == "check":
            raise LockError(f"{len(problems)} pinned consumer(s) not synchronized")
        raise LockError(f"{len(problems)} structural problem(s), sync stopped")
    if ns.action == "sync":
        print("ChangedConsumers=" + str(len(changes)))
        if ns.diff:
            for path, (old, new) in changes.items():
                before = old.decode("utf-8-sig").splitlines(keepends=True)
                after = new.decode("utf-8-sig").splitlines(keepends=True)
                print("".join(difflib.unified_diff(before, after,
                                                     fromfile=str(path.relative_to(root)),
                                                     tofile=str(path.relative_to(root)) + " (locked)")))
        if ns.write:
            # Both file bytes and mode are retained; text operations only.
            # Create no extra repository files.  Each write is checked against
            # its already-read bytes to prevent unintended concurrent edits.
            applied = []
            try:
                for path, (original, output) in changes.items():
                    require(path.read_bytes() == original, f"concurrent modification: {path}")
                    path.write_bytes(output)
                    applied.append((path, original))
            except Exception:
                for path, original in reversed(applied):
                    path.write_bytes(original)
                raise
    print("MOZCOT_ZENZ_RUNTIME_LOCK=PASS")
    print("HistoricBaselinePins=NOT_TOUCHED")
    print("InstallerAndRuntimeState=NOT_MODIFIED")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (LockError, OSError, ValueError, KeyError, UnicodeError) as error:
        print(f"MOZCOT_ZENZ_RUNTIME_LOCK=FAIL: {error}", file=sys.stderr)
        sys.exit(1)
