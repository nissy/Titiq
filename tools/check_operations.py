# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Read project status, open PRs and local worktrees without changing them."""

import argparse
from collections import Counter
from html import unescape
import json
import re
import subprocess
import sys


REPO = 'repository(owner:"nissy",name:"Titiq")'
PROJECT = 'user(login:"nissy"){projectV2(number:1)'
FIELDS = {"優先度", "担当", "種別", "開発段階", "Status"}
ITEMS = """
    type content { ... on Issue { id } }
    fieldValues(first:30) { totalCount nodes {
      ... on ProjectV2ItemFieldSingleSelectValue {
        name field { ... on ProjectV2FieldCommon { name } }
      }
    }}
"""
ISSUES = """
    number state body
    blockedBy(first:50) { totalCount nodes { state } }
"""


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.PIPE)


def require(condition):
    if not condition:
        raise ValueError("incomplete result")


def fetch(connection, fields):
    project = connection == "items"
    root = PROJECT if project else REPO
    state = ",states:OPEN" if connection == "pullRequests" else ""
    query = (f"query($endCursor:String){{{root}{{{connection}(first:50,after:$endCursor{state}){{"
             "totalCount pageInfo{hasNextPage endCursor} nodes{id " + fields + "}" +
             ("}}}}" if project else "}}}"))
    pages = json.loads(run("gh", "api", "graphql", "--paginate", "--slurp", "-f", "query=" + query))
    require(pages)
    result = {}
    expected = None
    for index, page in enumerate(pages):
        require(not page.get("errors"))
        data = page["data"]
        parent = data["user"]["projectV2"] if project else data["repository"]
        batch = parent[connection]
        if expected is None:
            expected = batch["totalCount"]
        require(batch["totalCount"] == expected)
        require(batch["pageInfo"]["hasNextPage"] == (index + 1 < len(pages)))
        for node in batch["nodes"]:
            require(node["id"] not in result)
            result[node["id"]] = node
        require(batch["totalCount"] >= len(result))
    require(len(result) == batch["totalCount"])
    return result


def nodes(connection):
    values = connection["nodes"]
    require(len(values) == connection["totalCount"] and all(v is not None for v in values))
    return values


def audit(items, issues, prs, full=False):
    board = {}
    for item in items.values():
        require(item["type"] in {"ISSUE", "DRAFT_ISSUE", "PULL_REQUEST"})
        if item["type"] != "ISSUE":
            continue
        key = item["content"]["id"]
        require(key in issues and key not in board)
        board[key] = {value["field"]["name"]: value["name"]
                      for value in nodes(item["fieldValues"]) if value.get("name")}
    yield "INFO", f"project issues={len(board)}, repository issues={len(issues)}, open PRs={len(prs)}"
    for key, issue in issues.items():
        number = f"#{issue['number']}"
        require(issue["state"] in {"CLOSED", "OPEN"})
        closed = issue["state"] == "CLOSED"
        if key not in board:
            if not closed:
                yield "ERROR", f"{number} Project 未登録"
            continue
        fields = board[key]
        missing = FIELDS - fields.keys()
        if missing:
            yield "ERROR", f"{number} 未設定 {', '.join(sorted(missing))}"
        status = fields.get("Status")
        if status and closed != (status == "Done"):
            yield "ERROR", f"{number} Issue の完了状態と Done が不一致"
        body = re.sub(r"<!--.*?-->", "", issue["body"], flags=re.S)
        checks = len(re.findall(r"(?m)^\s*[-*+] \[ \]\s+", body))
        if full and checks:
            yield ("REVIEW" if closed or status == "Done" else "INFO"), f"{number} 未完チェック {checks}"
        if status == "Blocked":
            plain = re.sub(r"<br\s*/?>", "\n", body, flags=re.I)
            plain = re.sub(r"[^\S\r\n]", " ", unescape(plain))
            plain = re.sub(r"[*_`]", "", plain)
            labels = {
                "保留理由": (r"(?:保留)?理由", r"依存先|待ち|blocked by \S"),
                "再開条件": (r"(?:再開条件|解除条件)", r"完了後|unblock"),
            }
            prefix = r"^[ +>#-]*(?:\d+[.)] +)?(?:\[[ xX]\] +)?"
            lines = {
                label: re.findall(rf"(?m){prefix}{field}(?=[:：\s]|$)(.*)$", plain)
                for label, (field, _) in labels.items()
            }
            labeled = any(lines.values())
            for label, values in lines.items():
                if labeled:
                    present = values and all(re.search(r"[^\W_]", value) for value in values)
                else:
                    present = re.search(labels[label][1], plain, re.I)
                if not present:
                    yield "REVIEW", f"{number} 本文で{label}を確認できず"
        blockers = nodes(issue["blockedBy"])
        if status == "Ready" and any(b["state"] == "OPEN" for b in blockers):
            yield "REVIEW", f"{number} Ready に未完了の先行課題あり"
        if full and not closed and blockers and all(b["state"] == "CLOSED" for b in blockers):
            level = "REVIEW" if status in {"Blocked", "Backlog"} else "INFO"
            yield level, f"{number} 先行課題がすべて終了。着手条件を確認"
    numbers = {i["number"] for i in issues.values()}
    for pr in prs.values():
        body = re.sub(r"<!--.*?-->", "", pr["body"], flags=re.S)
        refs = re.findall(r"(?i)(?:(?<![\w/])#|github\.com/nissy/titiq/issues/)(\d+)\b", body)
        if not numbers.intersection(map(int, refs)):
            yield "REVIEW", f"PR #{pr['number']} 本文の関連 Issue を確認"


def git(*args):
    return run("git", "--no-optional-locks", *args)


def worktrees(full=False):
    current = git("rev-parse", "--show-toplevel").rstrip("\n") if not full else None
    records = git("worktree", "list", "--porcelain", "-z").strip("\0").split("\0\0")
    require(records[0])
    for index, record in enumerate(records, 1):
        info = dict(field.partition(" ")[::2] for field in record.split("\0"))
        label = f"worktree {index} {info['HEAD'][:9]}"
        path = info["worktree"]
        if current and path != current:
            continue
        try:
            behind, ahead = map(int, git("rev-list", "--left-right", "--count",
                                        "origin/main..." + info["HEAD"]).split())
            dirty = bool(git("-C", path, "status", "--porcelain", "-z"))
        except (OSError, subprocess.CalledProcessError):
            yield "ERROR", f"{label} 作業ツリーまたは origin/main を取得できず"
            continue
        if not full:
            level = "REVIEW" if behind or dirty else "INFO"
            yield level, f"現在の作業ツリー 遅れ={behind} 独自={ahead} 差分={dirty}"
            return
        held = dirty or ahead > 0 or "locked" in info
        action = "保留" if held else "用途要確認"
        if info.get("branch") == "refs/heads/main":
            action = "保留（main）"
        yield ("REVIEW" if held or behind else "INFO"), (
            f"{label} 差分={'あり' if dirty else 'なし'} origin/main に含む={'いいえ' if ahead else 'はい'} "
            f"遅れ={behind} 独自={ahead} {action}")


    require(full)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--full", action="store_true", help="Include historical checklists and all worktrees")
    full = parser.parse_args().full
    counts = Counter()
    for source, read in (("GitHub", lambda: audit(fetch("items", ITEMS), fetch("issues", ISSUES),
                                                fetch("pullRequests", "number body"), full)),
                         ("git", lambda: worktrees(full))):
        try:
            for level, message in read():
                counts[level] += 1
                print(level, message)
        except (OSError, subprocess.CalledProcessError, KeyError, ValueError, TypeError):
            print(f"ERROR {source} 取得不完全。接続・権限・取得件数を確認してください")
            counts["ERROR"] += 1
    print(" ".join(f"{key}={counts[key]}" for key in ("ERROR", "REVIEW", "INFO")))
    return int(bool(counts["ERROR"]))


if __name__ == "__main__":
    sys.exit(main())
