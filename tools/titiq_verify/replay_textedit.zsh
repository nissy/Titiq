#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# replay_textedit.zsh [revision]   (default: the original v2.1.0 tag)
# Run the archived Mac controller suite with the four combined-commit cases
# from the working tree. No VM, installation or changes to the archived ref.

emulate -L zsh
setopt err_exit pipe_fail no_unset
if (( $# > 1 )); then
  print -u2 "usage: ${0:t} [revision]"
  exit 2
fi

cd "${0:A:h:h:h}"
readonly revision=${1:-refs/tags/v2.1.0}
commit=$(git rev-parse --verify --end-of-options "${revision}^{commit}")
readonly controller=src/mac/mozc_imk_input_controller.mm
readonly tests=src/mac/mozc_imk_input_controller_test.mm
tmp=$(mktemp -d -t titiq_textedit)
trap 'rm -rf "$tmp"' EXIT

git archive "$commit" src | tar -xf - -C "$tmp"
expected=$(git rev-parse "${commit}:$controller")
actual=$(git hash-object "$tmp/$controller")
[[ $expected == $actual ]] || { print -u2 'Controller differs from archive'; exit 1; }
print "TextEditTraceReplay $revision ($commit), controller $actual"
python3 - "$tests" "$tmp/$tests" <<'PY'
from pathlib import Path
import sys

current, archived = map(Path, sys.argv[1:])
source, target = current.read_text(), archived.read_text()
start = "class TextEditTraceReplay :"
end = "TEST_F(TextEditTraceReplay, RestoredWord)"
anchor = "TEST_F(MozcImkInputControllerTest, WritingDirectionFollowsTheRemainingMark)"
if (source.count(start) != 1 or source.count(end) != 1
        or target.count(anchor) != 1 or start in target):
    sys.exit("Expected one current replay suite and a history without it")
# The archived suite ends before the conditional block closes.
suite = source[source.index(start):source.index(end)].replace("#ifndef TITIQ_TEXTEDIT_STRESS_TEST\n", "")
if suite.count("TEST_F(TextEditTraceReplay,") != 4 or suite.count("TEST_F(") != 4:
    sys.exit("Expected only the four TextEditTraceReplay cases")
fixture = current.with_name("textedit_trace_fixture.h").read_text()
archived.write_text(fixture + "\n" + target.replace(anchor, suite + anchor))
PY

# Use the existing dependency cache only with the matching module graph.
cmp "$tmp/src/MODULE.bazel" src/MODULE.bazel
cd src
"${BAZEL:-bazelisk}" test --package_path="$tmp/src:%workspace%" --config=oss_macos \
  -c opt --jobs=5 --local_test_jobs=1 --nocache_test_results --test_output=all \
  //mac:mozc_imk_input_controller_test 2>&1 | tee "$tmp/test.log"

LC_ALL=C awk -v suite="Test Suite 'TextEditTraceReplay'" '
  /^Test (Case|Suite) .* failed / { failed = 1 }
  index($0, suite " started at ") == 1 { started++ }
  index($0, suite " passed at ") == 1 && started { passed++ }
  /^Test Case .* TextEditTraceReplay::.* passed / {
    if (seen[$4]++) failed = 1
    count++
  }
  END {
    if (failed || started != 1 || passed != 1 || count != 4) {
      print "Expected four passing TextEditTraceReplay cases" > "/dev/stderr"
      exit 1
    }
  }
' "$tmp/test.log"
