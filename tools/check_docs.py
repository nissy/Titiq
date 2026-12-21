# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check new documentation problems against a merge base, including local edits."""

import argparse
from collections import Counter
from pathlib import Path
import posixpath
import re
import subprocess
import sys
from urllib.parse import unquote


def is_doc(path):
    return path in {"README.md", "CONTRIBUTING.md", ".github/pull_request_template.md"} or (
        path.startswith("docs/") and path.endswith(".md") and path.count("/") == 1)


LINK = re.compile(r'\]\(([^\s)]+)(?:\s+"[^"]*")?\)')
PATH = re.compile(r'`((?:src|docs|tools|\.github)/[\w./-]+\.[\w]+)`')
OLD = re.compile(
    r"origin/codex/feature-swift-phase2c|git update-index --assume-unchanged|"
    r"workflows (?:run|start) only (?:when started )?by hand|"
    r"^\s*(?:\$ )?tools/(?:check|titiq_verify/verify)\.zsh\s*$", re.I)
TEST = re.compile(r"\bTEST(?:_F|_P)?\s*\(\s*\w+\s*,\s*(\w+)|"
                  r"\b(?:func|def)\s+(\w+)\s*\(|-\s*\(void\)\s*(test\w+)")


def lines(text):
    """Keep fenced commands, but do not treat their contents as Markdown."""
    fence = ""
    history = 0
    for n, line in enumerate(text.splitlines(), 1):
        marker = re.match(r"^\s*(`{3,}|~{3,})", line)
        if marker:
            if not fence:
                fence = marker[1]
            elif marker[1].startswith(fence):
                fence = ""
            continue
        heading = None if fence else re.match(r"^ *(#{1,6})\s+(.+)", line)
        if heading and (not history or len(heading[1]) <= history):
            history = len(heading[1]) if re.match(
                r"過去の記録|旧版の記録|実験記録|Historical\b|History\b", heading[2], re.I) else 0
        yield n, line, bool(fence), history, heading


def anchors(text):
    ids = set()
    for _, line, fenced, _, heading in lines(text):
        if fenced:
            continue
        ids.update(re.findall(r'<a\s+(?:name|id)="([^"]+)"', line))
        if heading:
            title = re.sub(r'\[([^]]+)\]\([^)]+\)', r'\1', heading[2])
            slug = re.sub(r'[^\w -]', '', title.strip().lower()).replace(' ', '-')
            key, index = slug, 0
            while key in ids:
                index += 1
                key = f"{slug}-{index}"
            ids.add(key)
    return ids


def problems(files, docs):
    headings = {path: anchors(text) for path, text in docs.items()}
    directories = {str(parent) for f in files for parent in Path(f).parents}
    for path, text in docs.items():
        for n, line, fenced, history, _ in lines(text):
            if not history and OLD.search(line):
                yield ("REVIEW", path, "check legacy instruction", line.strip()), n
            if fenced:
                continue
            for link in LINK.findall(re.sub(r'`[^`]*`', '', line)):
                if re.match(r"(?:[a-zA-Z][\w+.-]*:|//)", link):
                    continue
                target, _, fragment = unquote(link).partition('#')
                target = target.partition('?')[0]
                base = '' if target.startswith('/') else posixpath.dirname(path)
                dest = posixpath.normpath(posixpath.join(base, target.lstrip('/'))) if target else path
                if dest not in files and dest not in directories:
                    yield ("ERROR", path, "missing target", link), n
                elif fragment and dest in headings and fragment not in headings[dest]:
                    yield ("ERROR", path, "missing heading", link), n
            if not history:
                for file in PATH.findall(line):
                    if file not in files:
                        yield ("REVIEW", path, "check file reference", file), n


def check(before, after, changed, read_old, read_new):
    old = {p: read_old(p) for p in before if is_doc(p)}
    new = {p: read_new(p) for p in after if is_doc(p)}
    existing = Counter(key for key, _ in problems(before, old))
    for key, n in problems(after, new):
        if existing[key]:
            existing[key] -= 1
        else:
            level, path, reason, value = key
            yield level, f"{path}:{n}: {reason}: {value}"

    current = {p: '\n'.join(line for _, line, _, history, _ in lines(text) if not history)
               for p, text in new.items()}
    guides_changed = old != new
    affected = set()
    for file in sorted(changed):
        if not file.startswith(("src/", "tools/", ".github/workflows/")) or file.endswith(".md"):
            continue
        affected.add(file)
        if "test" in file.lower() and file.endswith((".swift", ".cc", ".mm", ".py")):
            def names(text):
                return {m[m.lastindex] for m in TEST.finditer(text)}
            removed = names(read_old(file)) if file in before else set()
            if file in after:
                removed -= names(read_new(file))
            for name in sorted(removed):
                for path, text in current.items():
                    if re.search(rf"\b{re.escape(name)}\b", text):
                        yield "REVIEW", f"{path}: check removed test name {name} in {file}"

    if affected and not guides_changed:
        yield "REVIEW", f"{len(affected)} changed file(s), no guide changed; record why once in the PR"
    for path, text in current.items():
        if old.get(path) == new[path] and any(file in text for file in affected):
            yield "INFO", f"{path}: references changed files"


def git(*args):
    return subprocess.check_output(["git", *args], text=True)


def paths(*args):
    return set(git(*args).split('\0')) - {''}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True)
    base = git("merge-base", "HEAD", parser.parse_args().base).strip()
    before = paths("ls-tree", "-rz", "--name-only", base)
    after = paths("ls-files", "-z", "--cached", "--others", "--exclude-standard")
    after -= paths("ls-files", "-z", "--deleted")
    changed = paths("diff", "--no-renames", "--name-only", "-z", base, "--") | (after - before)

    def read_new(path):
        if Path(path).is_symlink():
            raise ValueError(f"cannot check symlink: {path}")
        return Path(path).read_text(encoding="utf-8")

    counts = Counter()
    for level, message in sorted(check(before, after, changed,
                                       lambda p: git("show", f"{base}:{p}"), read_new)):
        print(level, message)
        counts[level] += 1
    if counts["REVIEW"]:
        print("Record each REVIEW decision and reason in the PR.")
    print(f"Docs: {counts['ERROR']} error(s), {counts['REVIEW']} item(s) to review")
    return int(bool(counts["ERROR"]))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Documentation check failed: {error}")
