# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Check who owns undoable learning (#330, #340), who may ask for a
conversion without the context of the field (#483) and what a round of the
retry key brings back (#541)."""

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
        "expire Undo on a client revision change (#328) and discard retry (#541)",
        "const commands :: Input & input = command . input ( ) ; "
        "if ( ! input . has_context ( ) || ! input . context ( ) . has_revision ( ) ) return ; "
        "const auto delegated = std :: exchange ( delegated_backspace_revision_ , std :: nullopt ) ; "
        "if ( ClientRevisionChanged ( command ) ) { DiscardRetry ( ) ; "
        "if ( delegated != input . context ( ) . revision ( ) ) { "
        "context_ -> mutable_converter ( ) -> RenewLearningContext ( FieldLearningEnd ( ) ) ; } ClearUndoContext ( ) ; } "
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


# #483. A request without the context of the field is an ordinary one: under
# protection it could learn, show the external dictionary or finish an undo.
REQUEST = "src/request/conversion_request.h"
ENGINE = "src/engine/engine_converter"
BUILDER = "ConversionRequestBuilder"
# What a file may do besides ConversionRequestBuilder::From(request).
BUILDERS = {
    # The one entry for the user's input.
    f"{ENGINE}.h": [f"{BUILDER} RequestBuilder ("],
    f"{ENGINE}.cc": [f"{BUILDER} EngineConverter :: RequestBuilder (",
                     f"{BUILDER} builder ( learning_context_ -> id , context ) ;"],
    # Lookups in the dictionary, on behalf of no field.
    "src/converter/converter.cc": [f"{BUILDER} ( )"],
    "src/converter/reverse_converter.cc": [f"{BUILDER} ( )"],
    "src/prediction/user_history_predictor.cc": [f"{BUILDER} ( )"],
}
# The context of the edit itself, filled from the input.
CONTEXTS = {"src/session/ime_context.h": ["Context client_context ;"]}
# Tools for evaluation, which are not in the product.
TOOLS = {
    "src/converter/converter_main.cc",
    "src/converter/immutable_converter_main.cc",
    "src/converter/quality_regression_util.cc",
    "src/converter/zenz_verify_proto_main.cc",
    "src/session/zenz_verify_eval_main.cc",
}
SETTERS = ("SetContext", "SetContextView", "SetConversionRequest", "SetConversionRequestView")


def request_violations(path, stream):
    words = [token for token, _ in stream]
    allowed = Counter([*BUILDERS.get(path, ()), *CONTEXTS.get(path, ())])
    typed = path.startswith(("src/engine/", "src/session/"))
    for i, (token, line) in enumerate(stream):
        def at(offset, pattern):
            expected = pattern.split()
            return words[i + offset:i + offset + len(expected)] == expected

        def empty():
            return (any(at(1, made) for made in ("( )", "{ }", "> ( )"))
                    or re.fullmatch(r"[A-Za-z_]\w*", "".join(words[i + 1:i + 2]))
                    and any(at(2, made) for made in (";", "{ }", "= { }")))

        if token == BUILDER and not at(1, ":: From ("):
            match = next((use for use in allowed if allowed[use] and at(0, use)), None)
            if match is None:
                yield line, ("start a request from the field's context (RequestBuilder) "
                             "or from another request (From)")
            else:
                allowed[match] -= 1
        elif token in SETTERS and words[i - 1] in (".", "->") and at(1, "("):
            yield line, "give the context when the request is started"
        elif token == "ConversionRequest" and empty():
            yield line, "a request made without a builder is not protected"
        elif token == "Context" and typed and (at(1, ":: default_instance") or empty()):
            match = next((use for use in allowed if allowed[use] and at(0, use)), None)
            if match is None:
                yield line, "an empty context says that the field is not protected"
            else:
                allowed[match] -= 1
    for use, left in allowed.items():
        if left:
            yield 1, f"expected {left} more: {use}"


# #541. A round of the retry key ends in the state it started from. Each
# member of Session is brought back or left alone on purpose, in one list.
HEADER = Path("src/session/session.h")
RETRY_LISTS = ("kRetryRestored", "kRetryRestoredInPart", "kRetryLeftAlone")


def retry_violations(stream):
    words = [token for token, _ in stream]
    start = next((i for i in range(len(words)) if words[i:i+3] == ["class", "Session", "{"]), None)
    if start is None:
        yield 1, "class Session not found"
        return
    members, listed = {}, Counter()
    nesting, parens, owner, value = 0, 0, None, False
    for i in range(start + 2, len(stream)):
        token, line = stream[i]
        if nesting == 1 and token in RETRY_LISTS and words[i+1] == "{":
            owner = token
        if owner and words[i-3:i] == ["&", "Session", "::"]:
            listed[token] += 1
        parens += int(token == "(") - int(token == ")")
        # Whatever stands around the name (an array, an annotation, another
        # name after a comma), but not in the value given to it.
        if nesting == 1 and not parens:
            value = token == "=" or value and token not in (";", ",")
            if not value and re.fullmatch(r"[A-Za-z]\w*_", token):
                members[token] = line
        nesting += int(token == "{") - int(token == "}")
        if owner and token == "}":
            owner = None
        if not nesting:
            break
    for name, line in members.items():
        if listed[name] != 1:
            yield line, f"{name}: name it once in {', '.join(RETRY_LISTS)}"
    if not members:
        yield 1, "no member of Session found"


def product_files():
    names = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
         "src/*.cc", "src/*.h", "src/*.mm"], check=True, capture_output=True, text=True,
    ).stdout.split("\0")
    word = re.compile(r"ConversionRequest|\bContext\b")
    for name in sorted(set(names) - TOOLS - {"", REQUEST}):
        path = Path(name)
        if (name.endswith("_test.cc") or "/testing/" in name or not path.is_file()
                or not word.search(path.read_text(encoding="utf-8", errors="replace"))):
            continue
        yield name


if __name__ == "__main__":
    errors = [(SOURCE, *error) for error in violations(list(tokens(SOURCE)))]
    errors += [(HEADER, *error) for error in retry_violations(list(tokens(HEADER)))]
    for name in product_files():
        errors += [(name, *error) for error in request_violations(name, list(tokens(name)))]
    for name, number, reason in errors:
        print(f"{name}:{number}: error: {reason}")
    sys.exit(bool(errors))
