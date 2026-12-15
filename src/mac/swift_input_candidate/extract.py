"""Generate the one-case C++ include from two immutable old sources."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re

SOURCE_SHA = "e24115c1e95778f68a68ccac7c333c069e7576034f01e071f1b5b1e1f6e89573"
FIXTURE_SHA = "23de4f448d180a8d9dd424fbda3d4af8ffa3fa9b7198a6fffbfb572bfd5d1fc2"
NAME = "space_with_live_conversion_off"
CHECK_KEYS = ("marked", "focused", "list")
LETTER_CODES = {
    "a": 0, "i": 34, "j": 38, "o": 31, "u": 32, "n": 45, "f": 3, "k": 40,
}
KEY_CODES = {"Space": 49, "Down": 125}

def sha(data):
    return sha256(data).hexdigest()

def require(ok, message):
    if not ok:
        raise ValueError(message)

def between(s, first, last):
    require(s.count(first) == 1, f"missing or duplicate start marker: {first!r}")
    start = s.index(first)
    require(last in s[start + len(first):], f"missing end marker: {last!r}")
    end = s.index(last, start + len(first))
    return s[start:end]

def raw_scenario(source):
    fixture = json.loads(source)
    cases = [item for item in fixture if item.get("name") == NAME]
    require(len(cases) == 1, "missing or duplicate source scenario")
    signature = f'  {{\n    "name": "{NAME}",'
    require(source.count(signature) == 1, "source scenario no longer has one raw source span")
    start = source.index(signature) + 2
    parsed, end = json.JSONDecoder().raw_decode(source, start)
    require(parsed == cases[0], "raw scenario mismatch")
    require(set(parsed) == {"name", "description", "config", "steps"}, "unsupported scenario")
    require(parsed["config"] == {"live_conversion": False, "suggest": False},
            "unsupported scenario config")
    require(all(type(value) is bool for value in parsed["config"].values()), "non-boolean config")
    return parsed, source[start:end]

def matcher(source):
    focused = between(source, "std::string FocusedCandidate() {",
                      "\n\nvoid RunChecks(NSDictionary *want")
    view_shown = between(source, "bool ViewShown(NSString *view_class) {",
                         "\n\n// The text that names the correction")
    suffix = (
        '    } else {\n      Expect(false, at + "unknown check " + k);\n'
        '    }\n  }\n  g_marked_seen.clear();\n}'
    )
    run = between(source, "void RunChecks(NSDictionary *want",
                  "\n\n// Draws this process's own windows")
    require(run.endswith(suffix) and run.count(suffix) == 1, "original failure suffix missing")
    run = run[:-len(suffix)]
    # No fixture check observes g_marked_seen; do not add that dependency.
    suffix = suffix.replace("  g_marked_seen.clear();\n", "")
    head = between(run, "void RunChecks(NSDictionary *want", '  NSWindow *ruby = ')
    mark = between(run, "  const NSRange marked_range", '    if (k == "text") {')
    branches = {}
    for key, next_key in (("marked", "never_marked"), ("focused", "focused_index"),
                          ("list", "status_tag")):
        original = between(run, f'    }} else if (k == "{key}") {{',
                           f'    }} else if (k == "{next_key}") {{')
        require(original.count("      Expect(") == 1, f"{key}: missing or extra Expect")
        branches[key] = original
    require("ViewShown(look::kCandidateView);" in branches["list"],
            "list no longer uses the visibility observer")
    require("g_last.output().candidate_window()" in focused,
            "focused search no longer reads rendered candidates")
    require("g_editor.string substringWithRange:marked_range" in mark,
            "marked no longer reads the editor range")
    inner = "".join(branches[key] for key in CHECK_KEYS)
    inner = inner.replace("    } else if", "    if", 1)  # Only chain opening is new.
    return view_shown + "\n\n" + focused + "\n\n" + head + mark + inner + suffix + "\n"

def checkpoint(label, key, value):
    if key == "marked" and type(value) is str:
        expectation, observed = "composition shows " + value, value
    elif key == "focused" and type(value) is str:
        expectation, observed = "focused candidate is " + value, value
    elif key == "list" and type(value) is bool:
        expectation = "a list is shown" if value else "no list is shown"
        observed = "shown" if value else "hidden"
    else:
        raise ValueError(f"unsupported original check {key!r} or type")
    return {"kind":"check", "predicate":key, "what":label + ": " + expectation,
            "expect_observed":observed}

def order_of_events(case):
    sequence = []
    for step in case["steps"]:
        if set(step) == {"type"}:
            for char in step["type"]:
                require(char in LETTER_CODES, "unsupported letter")
                sequence.append({"kind":"key", "key":char, "key_code":LETTER_CODES[char]})
        elif set(step) == {"key"} and step["key"] in KEY_CODES:
            key = step["key"]
            sequence.append({"kind":"key", "key":key, "key_code":KEY_CODES[key]})
        elif set(step) == {"check", "label"} and type(step["label"]) is str:
            items = [checkpoint(step["label"], k, v) for k, v in step["check"].items()]
            require(bool(items), "empty original checkpoint")
            sequence.append({"kind":"checkpoint", "checks":items})
        elif set(step) == {"capture"} and step["capture"] in {"first_space", "second_space"}:
            sequence.append({"kind":"capture", "capture":step["capture"]})
        else:
            raise ValueError("unsupported source step")
    count = lambda k: sum(x["kind"] == k for x in sequence)
    assertions = sum(len(x["checks"]) for x in sequence if x["kind"] == "checkpoint")
    require((count("key"), count("checkpoint"), assertions, count("capture")) == (17, 4, 7, 2),
            "unexpected shape of the original scenario")
    return sequence

def build(source, fixture):
    require(sha(source) == SOURCE_SHA, "old matcher source SHA-256 mismatch")
    require(sha(fixture) == FIXTURE_SHA, "old scenario file SHA-256 mismatch")
    original, raw = raw_scenario(fixture.decode("utf-8"))
    exact_code = matcher(source.decode("utf-8"))
    delim = "TQ_SPACEOFF"
    require(')' + delim + '"' not in raw, "raw string delimiter collision")
    raw_bytes = raw.encode("utf-8")
    manifest = {
        "schema": "titiq-liveeditor-one-case-plan-v1",
        "source_sha256": SOURCE_SHA,
        "fixture_sha256": FIXTURE_SHA,
        "case": NAME,
        "case_sha256": sha(raw_bytes),
        "matcher_body_sha256": sha(exact_code.encode("utf-8")),
        "config": original["config"],
        "sequence": order_of_events(original),
    }
    header = (
        "// Generated by extract.py from two SHA-256-pinned original files. Do not edit.\n"
        f'constexpr char kUnchangedFixtureSHA[] = "{FIXTURE_SHA}";\n'
        f'constexpr char kUnchangedCaseSHA[] = "{manifest["case_sha256"]}";\n'
        f'constexpr char kUnchangedMatcherBodySHA[] = "{manifest["matcher_body_sha256"]}";\n'
        f'constexpr char kUnchangedScenario[] = R"{delim}({raw}){delim}";\n'
        f"{exact_code}"
    ).encode("utf-8")
    manifest["include_sha256"] = sha(header)
    return header, manifest

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("source", type=Path)
    p.add_argument("fixture", type=Path)
    p.add_argument("include", type=Path)
    p.add_argument("manifest", type=Path)
    args = p.parse_args()
    if len({p.resolve() for p in (args.source, args.fixture, args.include, args.manifest)}) != 4:
        p.error("input and output files must be distinct")
    try:
        header, manifest = build(args.source.read_bytes(), args.fixture.read_bytes())
        args.include.write_bytes(header)
        args.manifest.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    except (OSError, ValueError) as e:
        p.exit(1, f"HOLD_SOURCE: {e}\n")

if __name__ == "__main__":
    main()
