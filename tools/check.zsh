#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs every local check of a macOS change in one go: the CI lint stages,
# result checks, Bazel tests, the
# pre-install check (tools/titiq_verify/verify.zsh) and the install-and-type
# check in a throwaway VM (tools/titiq_vm/e2e_textedit.zsh). It ends with one
# line per stage. Failures return 1, a verify window safety stop returns 4. See
# docs/titiq_verification.md.
#
# The tests that open windows (tag shows_windows: the settings window's) run
# in a throwaway VM (tools/titiq_vm/xctests.zsh), never on this Mac, so that
# no window appears in front of the person working and no key typed here
# reaches them.
#
#   check.zsh [--all | --base=<ref>] [--no-verify] [--no-vm] [--lint-only[=macos] | --tests-only]
#
#   --all        Run every macOS test instead of the affected ones, and the
#                VM check whatever changed.
#   --base=<ref> Compare with `git merge-base HEAD <ref>` (default: main).
#                Commit sources before the conversion comparison. Other checks include local edits.
#   --no-verify  Skip verify.zsh. The local conversion comparison still runs.
#   --no-vm      Skip the VM check and the tests that run in a VM.
#   --lint-only  Run boundary, state and documentation checks, SwiftLint and buildifier.
#   --lint-only=macos  Run the same lint except buildifier (separate Linux job).
#   --tests-only Run affected Bazel tests and the TextEdit stress comparison
#                (tools/check_selection_test.zsh).
#
# The VM check runs when something under src/ or tools/titiq_vm/ changed.
# It and the tests that run in a VM are skipped, with the reason, when Tart or
# the golden VM (tools/titiq_vm/make_golden.zsh) is missing, or when two
# macOS VMs run already (the most macOS allows).
#
# Environment: BAZEL (default: bazelisk or bazel on PATH), BAZEL_STARTUP_ARGS.

emulate -L zsh
setopt err_exit no_unset pipe_fail extended_glob

readonly HERE=${0:A:h}
readonly ROOT=${HERE:h}
readonly SRC_DIR=$ROOT/src
readonly MOZC_LOG_DIR=$HOME/Library/Logs/Titiq

# Keep these in step with .github/workflows/lint.yaml.
readonly SWIFTLINT_VERSION=0.61.0
readonly BUILDIFIER_VERSION=10.2.0

# The options the tests are built with: the same as the shipped IME.
# verify.zsh adds a --define and builds in its own output base, so running it
# does not discard the analysis cache of these tests. --config=oss_macos also
# applies .bazelrc's `test:macos_env --test_tag_filters=-nomac`.
readonly BAZEL_OPTS=(-c opt --config=oss_macos)

die() { print -u2 -- "check: $*"; exit 2; }
note() { print -- "check: $*"; }

all=0 base=main run_verify=1 run_vm=1 only= buildifier_off=
for arg in "$@"; do
  case $arg in
    --all) all=1 ;;
    --base=*) base=${arg#--base=} ;;
    --no-verify) run_verify=0 ;;
    --no-vm) run_vm=0 ;;
    --lint-only) only=lint; buildifier_off= ;;
    --lint-only=macos) only=lint; buildifier_off=--lint-only=macos ;;
    --tests-only) only=tests ;;
    -h|--help) sed -n '2,34p' $0; exit 0 ;;
    *) die "unknown option: $arg (see --help)" ;;
  esac
done

TMP=$(mktemp -d -t titiq_check)
trap 'rm -rf -- $TMP' EXIT

# Prints how to install a missing tool and fails.
need() {
  local tool=$1
  command -v $tool >/dev/null && return 0
  print -u2 -- "check: $tool not found. Install it with: brew install $tool"
  return 1
}

# Warns when the local tool is not the version CI pins.
check_version() {
  local tool=$1 want=$2 have=$3
  if [[ -z $have ]]; then
    print -u2 -- "check: warning: cannot tell the $tool version; CI uses $want"
  elif [[ $have != $want ]]; then
    print -u2 -- "check: warning: $tool is $have; CI uses $want"
  fi
}

stage_swiftlint() {
  need swiftlint || return 1
  check_version swiftlint $SWIFTLINT_VERSION "$(swiftlint version 2>/dev/null || true)"
  zsh -f "$HERE/check_swiftlint_test.zsh" >/dev/null || return 1
  (cd $ROOT && zsh -f tools/check_swiftlint.zsh)
}

buildifier_version() {
  local v
  v=$(buildifier --version 2>/dev/null | sed -n 's/^buildifier version: *//p')
  # Builds made with `go install` or Homebrew report "redacted"; ask Homebrew.
  if [[ $v != [0-9]* ]] && command -v brew >/dev/null &&
     [[ ${$(command -v buildifier):A} == ${$(brew --prefix):A}/* ]]; then
    v=$(brew list --versions buildifier 2>/dev/null | awk '{print $2}')
    v=${v%_<->}
  fi
  [[ $v == [0-9]* ]] && print -- $v
  return 0
}

stage_buildifier() {
  need buildifier || return 1
  check_version buildifier $BUILDIFIER_VERSION "$(buildifier_version)"
  (cd $SRC_DIR && buildifier --mode=diff -r .)
}

bz() { "$bazel" ${=BAZEL_STARTUP_ARGS:-} "$@"; }

# Runs a Bazel query command; shows its log only when it fails.
bz_query() {
  local log=$TMP/query.log
  if ! bz "$@" 2>$log; then
    cat $log >&2
    return 1
  fi
}

# Prints the Bazel package (relative to src/) of a path relative to src/:
# the nearest directory with a BUILD file. Empty output: none.
package_of() {
  local dir=${1:h}
  while true; do
    [[ $dir == . ]] && dir=
    if [[ -f $SRC_DIR/${dir:+$dir/}BUILD.bazel || -f $SRC_DIR/${dir:+$dir/}BUILD ]]; then
      print -r -- "pkg:$dir"
      return 0
    fi
    [[ -z $dir ]] && return 0
    dir=${dir:h}
  done
}

# Prints a Python 3 to run the graph walk with; python3.12 first, because
# the system python3 can be old.
find_python() {
  local p
  for p in $HOME/.local/bin/python3.12 ${commands[python3.12]:-} ${commands[python3]:-}; do
    [[ -x $p ]] && { print -- $p; return 0; }
  done
  print -u2 -- "check: python3 not found"
  return 1
}

# Finds the tests to run, into the array `targets`. A change to the build
# setup selects every test.
select_tests() {
  # The universe is every macOS test: tests(//...) without those tagged
  # nomac (as .bazelrc's test_tag_filters) or manual (as //... skips them).
  # Why this set:
  # - `query` (not cquery) lists tests without analysing them, so //...
  #   is safe here even though some targets do not build on macOS.
  # - `query rdeps(...)` cannot be used: it is not configuration-aware, so it
  #   follows every select() branch into packages that are absent from this
  #   tree (//data_manager/android, //supplemental_model).
  # - `cquery` resolves select() for macOS, but //... (or //gui/..., //mac/...)
  #   as its universe analyses targets that are broken on macOS (e.g.
  #   //mac:keystone_install). An explicit list of tests analyses only what
  #   those tests use.
  local -a universe
  universe=(${(f)"$(bz_query query --output=label \
    'tests(//...) except attr(tags, "\bnomac\b|\bmanual\b", tests(//...))')"}) || return 1

  if (( all )); then
    targets=($universe)
    return 0
  fi

  local merge_base
  merge_base=$(git -C $ROOT merge-base HEAD $base) || return 1
  local out entry f dest
  local -a paths changed
  out=$(git -C $ROOT diff --name-only --no-renames -z $merge_base --) || return 1
  paths=(${(0)out})
  out=$(git -C $ROOT ls-files --others --exclude-standard -z) || return 1
  paths+=(${(0)out})
  changed=(${(M)paths:#src/*})

  # Git reports the target path, but Bazel sees the link as its input.
  # Resolve the link text even when the target was deleted.
  out=$(git -C $ROOT ls-files --stage -z -- src) || return 1
  for entry in ${(0)out}; do
    [[ $entry == 120000\ * ]] || continue
    f=${entry#*$'\t'}
    [[ -L $ROOT/$f ]] || continue
    dest=$(readlink "$ROOT/$f") || return 1
    [[ $dest == /* ]] || dest=$ROOT/${f:h}/$dest
    dest=${dest:a}
    if (( ${paths[(Ie)${dest#$ROOT/}]} )); then
      changed+=$f
    fi
  done
  changed=(${(u)changed})
  note "${#changed} changed input(s) under src/ including linked files since ${merge_base[1,9]} ($base)"

  # Map each file to labels: an existing file to its own label; a BUILD file
  # or a deleted file to every target of its package.
  local rel pkg
  local -a file_labels whole_pkgs
  for f in $changed; do
    rel=${f#src/}
    case $rel in
      # .bazeliskrc pins the Bazel version (USE_BAZEL_VERSION); .bazelignore
      # decides which packages exist.
      (MODULE.bazel|MODULE.bazel.lock|.bazelrc|.bazeliskrc|.bazelversion|.bazelignore|*.bzl|bazel/*)
        note "$f changes the build setup; running every test"
        targets=($universe)
        return 0 ;;
    esac
    pkg=$(package_of $rel) || return 1
    [[ -n $pkg ]] || continue
    pkg=${pkg#pkg:}
    if [[ ${rel:t} == (BUILD|BUILD.bazel) || ! -e $SRC_DIR/$rel ]]; then
      whole_pkgs+=$pkg
    else
      file_labels+="//$pkg:${rel#${pkg:+$pkg/}}"
    fi
  done
  if (( ! ${#file_labels} && ! ${#whole_pkgs} )); then
    targets=()
    return 0
  fi

  # Walk the dependency graph backwards from the changed files to the tests.
  # cquery's own rdeps() is not used: here it reports a select() condition
  # (//:compiler_msvc_like) as depending on //zenz:wire_protocol, and through
  # it selects nearly every test for any change. The graph of configured
  # targets from deps() has no such edge. Tool and implicit dependencies
  # stay in, so a change to a generator selects the tests of its output.
  local graph=$TMP/deps.dot
  bz_query cquery $BAZEL_OPTS --output=graph --nograph:factored \
    "deps(set($universe))" >$graph || return 1
  local python
  python=$(find_python) || return 1
  targets=(${(f)"$(print -l -- $universe | $python -I -c '
import collections, re, sys
graph, labels, pkgs = sys.argv[1], set(sys.argv[2].split()), sys.argv[3].split()
tests = set(sys.stdin.read().split())
rdeps = collections.defaultdict(set)
for line in open(graph):
    m = re.match(r"\s*\"([^\"]+)\" -> \"([^\"]+)\"", line)
    if m:
        rdeps[m.group(2)].add(m.group(1))
        rdeps[m.group(1)]  # make every node a key, tests included
label = lambda node: node.split(" ")[0]
# A changed file that no rule uses (a README) matches no node.
todo = [n for n in rdeps if label(n) in labels or
        any(label(n).startswith("//%s:" % p) for p in pkgs)]
seen = set(todo)
while todo:
    for n in rdeps[todo.pop()] - seen:
        seen.add(n)
        todo.append(n)
print("\n".join(sorted({label(n) for n in seen} & tests)))
' $graph "$file_labels" "${(u)whole_pkgs}")"}) || return 1
  return 0
}

# The four counterexamples must run even when the normal selection is empty.
# Keep their raw test failures separate from the verdict on regressions.
stage_stress() {
  local python rc=0 events=$TMP/stress.json
  python=$(find_python) || return 1
  [[ -n $bazel ]] || return 1
  cd $SRC_DIR || return 1
  bz test $BAZEL_OPTS --features=swift.enable_testing --nocache_test_results \
    --flaky_test_attempts=1 --build_event_json_file=$events -- \
    //mac:textedit_stress_test //mac/swift_input:textedit_stress_test >$TMP/stress.log 2>&1 || rc=$?
  if ! "$python" -I -B "$HERE/check_textedit_stress.py" "$events" "$rc"; then
    cat $TMP/stress.log >&2
    return 1
  fi
}

stage_test() {
  bazel=${BAZEL:-$(command -v bazelisk || command -v bazel || true)}
  [[ -n $bazel ]] || { print -u2 -- "check: set BAZEL to the bazel binary"; return 1; }
  cd $SRC_DIR

  local -a targets
  select_tests || return 1
  # The tests that open windows go to the VM (stage_window_tests), with the
  # list of those that run in the developer build too.
  if (( ${#targets} )); then
    window_targets=(${(f)"$(bz_query query --output=label \
      "attr(tags, '\bshows_windows\b', set($targets))")"}) || return 1
    targets=(${targets:|window_targets})
  fi
  if (( ${#window_targets} )); then
    window_dev_targets=(${(f)"$(bz_query query --output=label \
      "attr(tags, '\balso_fastbuild\b', set($window_targets))")"}) || return 1
    note "${#window_targets} test(s) that open windows are left to the VM stage"
  fi
  window_selected=1
  if (( ! ${#targets} )); then
    if (( ${#window_targets} )); then
      note "no other test is affected by the change"
      skip_reason="all in the VM stage"
    else
      note "no test is affected by the change"
      skip_reason="nothing affected"
    fi
    return 0
  fi
  note "running ${#targets} test(s)"

  # Tests write *_test.log into the IME's log folder. Remove the ones this run
  # creates; logs that were there before are left alone.
  local -a logs_before logs_after
  logs_before=($MOZC_LOG_DIR/*_test.log(N))
  local rc=0
  # The Swift contract tests use @testable import, disabled by default in opt.
  # Enable it only for a test run that needs it, never for packaging.
  local -a test_opts
  if (( ${targets[(Ie)//mac/swift_input:input_contract_test]} )); then
    test_opts+=(--features=swift.enable_testing)
  fi
  bz test $BAZEL_OPTS $test_opts --skip_incompatible_explicit_targets --test_output=errors \
    --output_filter=DONT_MATCH_ANYTHING -- $targets || rc=1
  # Some tests check parts that only the developer build (fastbuild) has, such
  # as the debug settings. They carry the also_fastbuild tag; run them in that
  # build too, or those checks never run. As in verify.zsh, a separate output
  # base keeps the analysis cache of the opt build above, and the symlinks go
  # into it so that src/bazel-bin keeps pointing at the opt build.
  local -a dev_targets
  local dev_base
  dev_targets=(${(f)"$(bz_query query --output=label \
    "attr(tags, '\balso_fastbuild\b', set($targets))")"}) || rc=1
  if (( ${#dev_targets} )); then
    note "running ${#dev_targets} test(s) in the developer build as well"
    if dev_base=$(bz info output_base 2>/dev/null); then
      dev_base=$dev_base-fastbuild
      bz --output_base=$dev_base test --config=oss_macos --symlink_prefix=$dev_base/fastbuild- \
        --skip_incompatible_explicit_targets --test_output=errors \
        --output_filter=DONT_MATCH_ANYTHING -- $dev_targets || rc=1
    else
      print -u2 -- "check: cannot get the Bazel output base"
      rc=1
    fi
  fi
  logs_after=($MOZC_LOG_DIR/*_test.log(N))
  logs_after=(${logs_after:|logs_before})
  if (( ${#logs_after} )); then
    rm -f -- $logs_after
    note "removed ${#logs_after} new test log(s) from $MOZC_LOG_DIR"
  fi
  return $rc
}

# Why a VM cannot be used now, into skip_reason; empty when one can.
vm_unavailable() {
  skip_reason=
  if ! command -v tart >/dev/null; then
    note "tart not found; see docs/titiq_vm.md"
    skip_reason="tart not found"
    return 0
  fi
  local golden=${TITIQ_VM_GOLDEN:-titiq-golden}
  if ! tart get $golden >/dev/null 2>&1; then
    note "no golden VM $golden; see docs/titiq_vm.md"
    skip_reason="no golden VM $golden"
    return 0
  fi
  # macOS runs at most two macOS VMs at a time; not a failure of the change.
  local running
  running=$(tart list --source local | awk 'NR > 1 && $NF == "running" { n++ } END { print n + 0 }')
  if (( running >= 2 )); then
    note "$running macOS VMs are running already (macOS allows 2)"
    skip_reason="$running VMs running"
  fi
  return 0
}

# Runs the tests that open windows, chosen by stage_test, in a throwaway VM.
# Without a VM they are skipped, not run here: their windows would come up
# in front of the person working.
stage_window_tests() {
  if (( ! window_selected )); then
    note "bazel test stopped before choosing the tests"
    skip_reason="tests not chosen"
    return 0
  fi
  if (( ! ${#window_targets} )); then
    note "no test that opens windows is affected by the change"
    skip_reason="nothing affected"
    return 0
  fi
  vm_unavailable
  if [[ -n $skip_reason ]]; then
    note "${#window_targets} test(s) that open windows not run: they run only in a VM"
    return 0
  fi
  # Wait a little for a VM slot that another run took since the check above.
  $HERE/titiq_vm/xctests.zsh --wait=60 ${window_dev_targets/#/--dev=} $window_targets
}

stage_session_results() {
  local python
  python=$(find_python) || return 1
  zsh -f "$HERE/titiq_verify/run_lock_test.zsh" || return 1
  zsh -f "$HERE/titiq_verify/verify_test.zsh" || return 1
  "$python" -I "$HERE/titiq_verify/session_matrix_test.py" || return 1
  "$python" -I -m unittest discover -s "$HERE/titiq_eval" -p '*_test.py'
}

# What the package installs, what the uninstaller removes and what the
# preinstall refuses, on temporary folders only (#311).
stage_installer_files() {
  local python
  python=$(find_python) || return 1
  "$python" -I "$ROOT/src/mac/preflight_titiq_release_test.py" || return 1
  "$python" -I "$ROOT/src/mac/check_package_names_test.py"
}

# LiveEditor with the Swift input controller, as in the PR checklist: the
# input the next package ships. The legacy controller lacks parts of it, such
# as the client window level the candidate panels follow (#307).
stage_verify() {
  $HERE/titiq_verify/verify.zsh --swift-input
}

# Installs the package in a throwaway VM and types into TextEdit. A simple
# rule decides whether to run: any change under src/ (most of it can reach
# the package) or tools/titiq_vm/.
stage_vm_e2e() {
  vm_unavailable
  [[ -z $skip_reason ]] || return 0
  if (( ! all )); then
    local merge_base out
    local -a changed
    merge_base=$(git -C $ROOT merge-base HEAD $base) || return 1
    out=$(git -C $ROOT diff --name-only --no-renames -z $merge_base -- src tools/titiq_vm) ||
      return 1
    changed=(${(0)out})
    out=$(git -C $ROOT ls-files --others --exclude-standard -z -- src tools/titiq_vm) ||
      return 1
    changed+=(${(0)out})
    if (( ! ${#changed} )); then
      note "nothing under src/ or tools/titiq_vm/ changed"
      skip_reason="nothing affected"
      return 0
    fi
  fi
  $HERE/titiq_vm/e2e_textedit.zsh
}

# Runs one stage and records its result.
typeset -a results window_targets window_dev_targets
window_selected=0
failed=0
run() {
  local name=$1 fn=$2 start=$SECONDS review_note=""
  # A stage that decides not to run sets skip_reason and returns 0.
  skip_reason=
  print -- "\n== $name"
  if $fn; then
    if [[ -n $skip_reason ]]; then
      results+="SKIP $name ($skip_reason)"
    else
      results+="PASS $name$review_note ($((SECONDS - start))s)"
    fi
  elif [[ $? == 4 && $fn == stage_verify ]]; then
    results+="FAIL $name (window safety stop)"
    failed=4
  else
    results+="FAIL $name ($((SECONDS - start))s)"
    failed=1
  fi
  cd $ROOT
}
skip() { results+="SKIP $1 ($2)"; }

stage_state() {
  local report rc=0
  report=$(zsh -f "$HERE/check_state.zsh" "$base") || rc=$?
  print -r -- "$report"
  if [[ $report =~ ' ([1-9][0-9]*) item[(]s[)] to review, ([0-9]+) reviewed$' ]]; then
    review_note=" ($match[2] of $match[1] reviewed)"
  fi
  return $rc
}
stage_quality() { zsh -f "$HERE/titiq_eval/check.zsh" "$base"; }
stage_docs() {
  local python
  python=$(find_python) || return 1
  "$python" -I -B "$HERE/check_docs.py" --base "$base" || return 1
  "$python" -I -B - "$HERE" <<'PYTHON'
import sys
import unittest

sys.path.insert(0, sys.argv[1])
suite = unittest.TestSuite()
for name in ("check_docs_test", "check_operations_test", "check_pr_results_test", "check_textedit_stress_test"):
    cases = unittest.defaultTestLoader.loadTestsFromName(name)
    if not cases.countTestCases():
        sys.exit(f"ERROR no audit tests in {name}")
    suite.addTests(cases)
result = unittest.TextTestRunner().run(suite)
sys.exit(not result.wasSuccessful() or bool(result.skipped))
PYTHON
}
stage_input() { zsh -f "$HERE/check_input.zsh"; }
stage_launch() { zsh -f "$HERE/check_launch.zsh"; }
stage_closed() { zsh -f "$HERE/check_closed_state.zsh"; }
stage_check_tests() {
  zsh -f "$HERE/check_state_test.zsh" && zsh -f "$HERE/check_input_test.zsh" && zsh -f "$HERE/check_selection_test.zsh"
}

# Each stage names its group once: --lint-only runs the lint group and
# --tests-only the tests group. A stage that is off says why.
stage() {
  local name=$1 group=$2 fn=$3 off=${4-}
  if [[ -n $only && $group != $only ]]; then
    skip $name --$only-only
  elif [[ -n $off ]]; then
    skip $name $off
  else
    run $name $fn
  fi
}

cd $ROOT
stage "Documentation and audit examples" lint stage_docs
stage "Swift input boundaries" lint stage_input
stage "State ownership and duplication" lint stage_state
stage "Launch boundary" lint stage_launch
stage "Closed state types" lint stage_closed
stage swiftlint lint stage_swiftlint
stage buildifier lint stage_buildifier "$buildifier_off"
stage "input boundaries and test selection examples" checks stage_check_tests
stage "VM setup model" checks "$HERE/titiq_vm/setup_test.zsh"
stage "VM typing model" checks "$HERE/titiq_vm/typing_test.zsh"
stage "XCTest result checks" checks "$HERE/titiq_vm/xctests_test.zsh"
stage "Trace word checks" checks "$HERE/titiq_vm/trace_words_test.zsh"
stage "Session result checks" checks stage_session_results
stage "Postinstall session steps" checks "$ROOT/src/mac/postflight_titiq_session_test.zsh"
stage "Installer file checks" checks stage_installer_files
stage "bazel test" tests stage_test
stage "TextEdit stress comparison" tests stage_stress
stage "Conversion quality and C++ checks" checks stage_quality
stage "window tests (VM)" vm stage_window_tests "$( (( run_vm )) || print -- --no-vm)"
stage verify verify stage_verify "$( (( run_verify )) || print -- --no-verify)"
if (( failed == 4 )); then
  skip vm-e2e "window safety stop"
else
  stage vm-e2e vm stage_vm_e2e "$( (( run_vm )) || print -- --no-vm)"
fi
print -- "\n== summary"
print -l -- $results
exit $failed
