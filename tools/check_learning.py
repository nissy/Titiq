# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check the ownership of undoable learning in Session (#330, #340)."""

from collections import Counter
from pathlib import Path
import re
import subprocess
import sys


SOURCE = Path("src/session/session.cc")


def tokens(path):
    # Like check_input.zsh, include inactive branches and need no generated headers.
    dump = subprocess.run(
        ["xcrun", "clang", "-x", "c++", "-fsyntax-only", "-Xclang",
         "-dump-raw-tokens", str(path)], check=True, capture_output=True, text=True,
    ).stderr
    # Even comments and raw strings can occupy multiple physical lines.
    record = re.compile(r"^(\w+) '(.*?)'\t[^\n]*Loc=<.*?:(\d+):\d+>$", re.M | re.S)
    for match in record.finditer(dump):
        kind, value, line = match.groups()
        if kind not in ("unknown", "comment"):
            yield (value if kind == "raw_identifier" or len(value) <= 2 else kind,
                   int(line))


OUTSIDE = "learning_outside_undo_"
KEEP = "LearningDisposition :: kKeep"
finish = f"ResolveLearning ( {OUTSIDE} , {KEEP} ) ;"
oldest = f"ResolveLearning ( undo_contexts_ . front ( ) . learning_id , {KEEP} ) ;"
entry = f"ResolveLearning ( entry . learning_id , {KEEP} ) ;"


# #342. Each is a short ownership handoff. Check the whole token sequence
# inside the named method so that a conditional or unreachable copy of the
# required operation cannot stand in for it. No line numbers or SDK headers.
HANDOFFS = {
    "FollowClientRevision": (
        "expire Undo on a client revision change (#328)",
        "const commands :: Input & input = command . input ( ) ; "
        "if ( ! input . has_context ( ) || ! input . context ( ) . has_revision ( ) ) return ; "
        "const auto delegated = std :: exchange ( delegated_backspace_revision_ , std :: nullopt ) ; "
        "if ( ClientRevisionChanged ( command ) ) { "
        "if ( delegated != input . context ( ) . revision ( ) ) { "
        "context_ -> mutable_converter ( ) -> RenewLearningContext ( ) ; } ClearUndoContext ( ) ; } "
        "client_revision_ = input . context ( ) . revision ( ) ;",
    ),
    "ClearUndoForCompositionEdit": (
        "move the last learning ID out before clearing text Undo (#327)",
        "const uint64_t learning = std :: exchange ( LastCommitLearning ( ) , 0 ) ; "
        "ClearUndoContext ( ) ; HoldLearningOutsideUndo ( learning ) ;",
    ),
    "HoldLearningOutsideUndo": (
        "release learning under private input or disabled persistence (#330)",
        f"{finish} {OUTSIDE} = learning_id ; "
        "if ( ! CanPersistPersonalization ( ) || context_ -> client_context ( ) . is_private_input ( ) ) "
        f"{{ {finish} }}",
    ),
}


def violations(stream):
    words = [token for token, _ in stream]
    found = Counter()
    owner = None
    nesting = 0
    body_start = 0
    for i, (token, line) in enumerate(stream):
        if i >= 2 and words[i-2:i] == ["Session", "::"] and words[i+1:i+2] == ["("] and not nesting:
            owner = token
        if owner:
            if not nesting and token == "{":
                body_start = i + 1
            nesting += int(token == "{") - int(token == "}")
            if token == "}" and not nesting:
                if owner in HANDOFFS:
                    found[owner] += 1
                    reason, expected = HANDOFFS[owner]
                    if words[body_start:i] != expected.split():
                        yield stream[body_start - 1][1], reason
                owner = None

        if token not in (OUTSIDE, "undo_contexts_", "FollowClientRevision"):
            continue

        def at(offset, pattern):
            expected = pattern.split()
            start = i + offset
            return start >= 0 and words[start:start + len(expected)] == expected

        def follows(pattern):
            return at(-len(pattern.split()), pattern)

        if token == "FollowClientRevision":
            if owner == token:
                continue  # The definition is checked above.
            if owner not in ("SendCommand", "SendKeyInternal") or not at(0, "FollowClientRevision ( * command ) ;"):
                yield line, "follow the revision only on commands that act"
            elif owner == "SendCommand" and not follows(
                    "if ( command -> input ( ) . command ( ) . type ( ) != commands :: SessionCommand :: GET_STATUS ) {"):
                yield line, "GET_STATUS must leave Undo intact (#328)"
            else:
                found[f"follow revision in {owner}"] += 1
            continue

        if token == OUTSIDE:
            if at(0, f"{OUTSIDE} ="):
                found["hold"] += 1
                if (owner != "HoldLearningOutsideUndo" or not follows(finish)
                        or not at(0, f"{OUTSIDE} = learning_id ;")):
                    yield line, "finish previous learning before replacing it in HoldLearningOutsideUndo"
            elif at(-2, finish):
                if owner in ("ClearUndoContext", "PushUndoContext"):
                    found[owner] += 1
            elif owner == "InsertReadingCharacter" and at(
                    -11, "CommitReadingWithPunctuation ( * before_punctuation , committed_here ? "
                    f"std :: exchange ( {OUTSIDE} , 0 ) : 0 , command ) ;"):
                found["punctuation"] += 1
            elif owner != "LastCommitLearning" or not at(-1, f": {OUTSIDE} ;"):
                yield line, "access learning only through its owner"
            continue

        if at(0, "undo_contexts_ . pop_front ( ) ;"):
            found[f"oldest in {owner}"] += 1
            if owner not in ("PushUndoContext", "CommitBeforeTurningOff") or not follows(oldest):
                yield line, "resolve the oldest learning before pop_front"
        elif at(0, "undo_contexts_ . pop_back ( ) ;"):
            found["pop"] += 1
            if (owner != "PopUndoContext"
                    or not follows("UndoEntry entry = std :: move ( undo_contexts_ . back ( ) ) ;")
                    or not at(6, f"undo_entry_pushed_ = false ; {entry}")):
                yield line, "resolve the learning moved out by PopUndoContext"
        elif at(0, "undo_contexts_ . clear ( ) ;"):
            found["clear"] += 1
            if owner != "ClearUndoContext" or not follows(
                    f"for ( UndoEntry & entry : undo_contexts_ ) {{ {entry} }}"):
                yield line, "resolve every learning before clearing Undo"
        elif at(0, "undo_contexts_ . push_back (") and owner == "PushUndoContext":
            continue
        elif at(1, ". back ( )") or at(1, ". front ( )"):
            # Other fields, e.g. zenz_turn_down, have their own lifetime.
            offset = 7 if at(5, ". learning_id") else 5
            if i + offset < len(words) and words[i + offset] in ("=", "+=", "-=", "++", "--"):
                yield line, "do not overwrite an Undo entry or its learning"
        elif at(1, ". empty ( )") or at(1, ". size ( )"):
            continue
        elif not at(-1, ": undo_contexts_ )"):
            yield line, "unexpected change to the Undo stack"

    for boundary in (*HANDOFFS, "follow revision in SendKeyInternal", "follow revision in SendCommand",
                     "hold", "pop", "clear", "punctuation", "ClearUndoContext", "PushUndoContext",
                     "oldest in PushUndoContext", "oldest in CommitBeforeTurningOff"):
        if found[boundary] != 1:
            yield 1, f"expected one learning boundary: {boundary}, found {found[boundary]}"


if __name__ == "__main__":
    errors = list(violations(list(tokens(SOURCE))))
    for number, reason in errors:
        print(f"{SOURCE}:{number}: error: {reason}")
    sys.exit(bool(errors))
