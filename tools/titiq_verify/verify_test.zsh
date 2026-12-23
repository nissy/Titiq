#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Exercise the real runners with inert checkers. No windows, shared sockets,
# installed profiles, or models. Run with zsh -f tools/titiq_verify/verify_test.zsh.
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
root=$(mktemp -d -t titiq_verify_test) || exit 1
readonly root
trap 'rm -rf -- "$root"' EXIT
readonly verify=$root/tools/titiq_verify
export HOME=$root TITIQ_VERIFY_OUTPUT_BASE=$root/build BAZEL=/usr/bin/true
readonly bin=$TITIQ_VERIFY_OUTPUT_BASE/verify-bin
mkdir -p $root/src $verify $bin/{session,mac}
cp $here/{verify.zsh,keep_failures.py,run_lock.zsh} $verify/
# No shared lock. Keep the real run directory creation and archival code.
print '\ntake_checker_lock() { return 0; }' >> $verify/run_lock.zsh
touch $bin/session/session_handler_main
cat > $verify/session_matrix.py <<'PY'
import os, sys
if '--list' in sys.argv:
  print('sample')
  print('editor_case' if sys.argv[-1].endswith('editor.json') else 'session_case')
else:
  status = 'SKIP' if os.getenv('SKIP_ALL') else os.getenv('SESSION_STATUS', 'PASS')
  out = next(a[len('--out='):] for a in sys.argv if a.startswith('--out='))
  os.makedirs(os.path.join(out, 'session_case'), exist_ok=True)
  with open(os.path.join(out, 'session_case', 'result.json'), 'w') as f:
    f.write('{"status": "%s"}' % status)
  print(status + ' session_case')
  sys.exit(int(os.getenv('SESSION_EXIT', '0')))
PY
# Exercise the lifecycle check's own LiveEditor invocation without a scorer.
cat > $verify/scorer_lifecycle_test.py <<'PY'
import os, sys, tempfile
from pathlib import Path
sys.path.insert(0, os.environ['TEST_LIB'])
from scorer_lifecycle_test import check_busy_slot
print('LIFECYCLE')
with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as lock:
  check_busy_slot(Path(os.environ['TEST_BUSY']), Path(tmp), lock)
PY
print "print('MISTAKES')" > $verify/scenario_errors_test.py
export TEST_LIB=$here TEST_BUSY=$bin/mac/busy
cat > $TEST_BUSY <<'SH'
#!/bin/zsh -f
for arg; do
  if [[ $arg = --out=* && $LIFECYCLE_MARKER = yes ]]; then
    mkdir -p ${arg#--out=}/.safety-stop
  fi
done
print 'FAIL busy lock_busy'
exit ${LIFECYCLE_EXIT:-1}
SH
chmod +x $TEST_BUSY
cat > $bin/mac/live_editor_qa <<'SH'
#!/bin/zsh -f
if [[ $1 == --print_input=1 ]]; then
  print "${TEST_INPUT:-legacy}"
  exit 0
fi
for arg; do
  case $arg in
    --out=*) out=${arg#--out=} ;;
    --jobs=*) print "EDITOR $arg" ;;
  esac
done
mkdir -p $out/sample.first_try
print initial > $out/sample.first_try/result.log
verdict=${EDITOR_STATUS:-PASS}
[[ -n ${SKIP_ALL:-} || -n ${SKIP_EDITOR:-} ]] && verdict=SKIP
mkdir -p $out/sample
print "{\"status\": \"$verdict\"}" > $out/sample/result.json
# A first try kept for a retry is not the scenario's report.
print '{"status": "FAIL"}' > $out/sample.first_try/result.json
print "$verdict sample"
[[ $MARKER = yes ]] && mkdir $out/.safety-stop
exit $EDITOR_EXIT
SH
chmod +x $bin/{mac/live_editor_qa,session/session_handler_main}

name=verify
fail() { print -u2 -- "FAIL $name: $*"; cat $root/log >&2; exit 1; }
check_run() {
  local name=$1 expected=$2 lifecycle=$3 rc=0
  export EDITOR_EXIT=$4 MARKER=$5
  shift 5
  zsh -f $verify/verify.zsh --no-build "$@" >$root/log 2>&1 || rc=$?
  [[ $rc = $expected ]] || fail "exit $rc, expected $expected"
  local run=${verify}/out/latest
  [[ $(grep -c '^EDITOR ' $root/log) = 1 ]] || fail 'editor calls'
  [[ $(grep -c '^LIFECYCLE' $root/log) = $lifecycle ]] || fail 'lifecycle calls'
  if (( expected == 4 )); then
    if grep -q "== Zenz scorer at rest" $root/log; then fail "started idle check"; fi
    grep -q 'window safety stop' $run/summary.txt || fail 'no reason'
    grep -q '^RESULT FAIL' $run/summary.txt || fail 'missing final summary'
    grep -q initial $verify/out/failures/${run:A:t}/editor/sample.first_try/result.log ||
      fail 'lost first attempt'
  fi
  print "PASS $name"
}

# Stage a dummy model for stops. The idle checker should never start.
model=$root/src/mac/installer/zenz_runtime/models/zenz-v3.2-small-Q5_K_M.gguf
mkdir -p $model:h $bin/zenz_scorer
touch $model
cp /usr/bin/false $bin/zenz_scorer/titiq_zenz_scorer
check_run full-stop 4 0 4 no
check_run parallel-stop 4 0 4 yes --jobs=4
grep -q '^EDITOR --jobs=4' $root/log || fail 'jobs'
check_run filtered-stop 4 0 4 no --only=sample
check_run editor-only-stop 4 0 4 no --editor-only
check_run marker-only 4 0 0 yes
SESSION_EXIT=1 check_run previous-failure 4 0 1 yes
LIFECYCLE_EXIT=4 check_run lifecycle-stop 4 1 0 no
LIFECYCLE_MARKER=yes check_run lifecycle-marker 4 1 0 no
rm $model
check_run ordinary-failure 1 1 1 no
check_run normal 0 1 0 no
grep -q '^MISTAKES' $root/log || fail 'scenario mistakes not checked on a full run'
check_run editor-only-mistakes 0 0 0 no --editor-only
grep -q '^MISTAKES' $root/log || fail 'scenario mistakes not checked with every LiveEditor scenario'
check_run filtered-no-mistakes 0 0 0 no --only=sample
if grep -q '^MISTAKES' $root/log; then fail 'scenario mistakes checked for a filtered run'; fi
# A set none of which ran checked nothing: all skipped is not a pass (#313).
# What ran counts, passed or not; the kept first try does not.
SKIP_ALL=1 check_run all-skipped 1 1 0 no
grep -q '^FAIL session scenarios: no scenario ran' $root/log || fail 'session set not refused'
grep -q '^FAIL LiveEditor scenarios: no scenario ran' $root/log || fail 'editor set not refused'
SKIP_EDITOR=1 check_run editor-skipped 1 0 0 no --editor-only
grep -q '^FAIL LiveEditor scenarios: no scenario ran' $root/log || fail 'editor-only set not refused'
SKIP_EDITOR=1 check_run one-set-skipped 1 1 0 no
if grep -q '^FAIL session scenarios' $root/log; then fail 'session set refused while it ran'; fi
grep -q '^FAIL LiveEditor scenarios: no scenario ran' $root/log || fail 'skipped set hidden by the other'
for st in FIXED KNOWN; do
  EDITOR_STATUS=$st check_run only-$st 0 0 0 no --editor-only
  if grep -q 'no scenario ran' $root/log; then fail "$st counted as not run"; fi
done
EDITOR_STATUS=FAIL check_run all-failed 1 0 1 no --editor-only
if grep -q 'no scenario ran' $root/log; then fail 'failed scenarios counted as not run'; fi
# A safety stop keeps its own status and reason, even when nothing ran.
SKIP_ALL=1 check_run skipped-stop 4 0 4 no --editor-only
if grep -q 'no scenario ran' $root/log; then fail 'stop reported as not run'; fi

# Use the actual argument selection, with no real Bazel invocation. Only
# the executables made by the stand-in are available to the runner.
cat > $root/build-selected <<'SH'
#!/bin/zsh -f
if [[ -n $ADD_MODEL ]]; then touch "$ADD_MODEL"; fi
for arg; do
  case $arg in
    //session:session_handler_main) touch "$HOME/build/verify-bin/session/session_handler_main"
      chmod +x "$HOME/build/verify-bin/session/session_handler_main" ;;
    //mac:live_editor_qa) cp "$HOME/editor" "$HOME/build/verify-bin/mac/live_editor_qa" ;;
    //zenz_scorer:titiq_zenz_scorer) cp /usr/bin/false "$HOME/build/verify-bin/zenz_scorer/titiq_zenz_scorer" ;;
    *) continue ;;
  esac
  print -r -- "$arg" >> "$HOME/targets"
done
SH
chmod +x $root/build-selected
cp $bin/mac/live_editor_qa $root/editor
check_targets() {
  local name=$1 expected=$2
  shift 2
  rm -f $bin/{mac/live_editor_qa,session/session_handler_main,zenz_scorer/titiq_zenz_scorer}
  : >$root/targets
  BAZEL=$root/build-selected EDITOR_EXIT=0 MARKER=no zsh -f $verify/verify.zsh "$@" >$root/log 2>&1 ||
    fail 'selected checkers failed'
  local -a built
  built=(${(f)"$(<$root/targets)"})
  [[ "$built" = "$expected" ]] || fail "built $built, expected $expected"
  grep -q '^Build: ' $verify/out/latest/summary.txt || fail 'missing build time'
  grep -q '^Checks: ' $verify/out/latest/summary.txt || fail 'missing check time'
  print "PASS $name"
}
session=//session:session_handler_main
editor=//mac:live_editor_qa
scorer=//zenz_scorer:titiq_zenz_scorer
check_targets session-only "$session" --session-only
check_targets editor-only "$editor" --editor-only
check_targets filtered "$editor" --only=editor_case
check_targets both-filtered "$session $editor" --only=sample
# A model appearing after target selection must not pick up an old scorer.
rc=0
ADD_MODEL=$model BAZEL=$root/build-selected EDITOR_EXIT=0 MARKER=no \
  zsh -f $verify/verify.zsh --editor-only >$root/log 2>&1 || rc=$?
[[ $rc == 2 ]] && grep -q 'model added' $root/log || fail 'late model'
print "PASS late-model"
check_targets staged "$editor $scorer" --editor-only
mkdir -p $root/tools/titiq_eval
print 'import os, sys; sys.exit(int(os.getenv("MEASURE_EXIT", "0")))' > $root/tools/titiq_eval/learning.py
old_run=${verify}/out/latest
previous=${old_run:A}
for expected in 0 2; do
  rc=0
  : >$root/targets
  MEASURE_EXIT=$expected BAZEL=$root/build-selected zsh -f $verify/verify.zsh --learning-only >$root/log 2>&1 || rc=$?
  [[ $rc == $expected && ${old_run:A} == $previous ]] || fail 'learning status or archive'
  [[ $(<$root/targets) == "$session"$'\n'"$scorer" ]] || fail 'learning targets'
done
rm $model
rc=0
zsh -f $verify/verify.zsh --learning-only >$root/log 2>&1 || rc=$?
[[ $rc == 2 ]] && grep -q 'needs the Zenz model' $root/log || fail 'learning without model'
print 'PASS learning-only'
check_targets full-without-model "$session $editor $scorer"
rc=0
zsh -f $verify/verify.zsh --no-build --editor-only --swift-input >$root/log 2>&1 || rc=$?
[[ $rc == 2 ]] && grep -q 'requested swift LiveEditor, found legacy' $root/log ||
  fail 'wrong input implementation accepted'
print "PASS stale-editor"
TEST_INPUT=swift check_run swift-editor 0 0 0 no --editor-only --swift-input
grep -q '^LiveEditor input: swift' $verify/out/latest/summary.txt || fail 'missing input implementation'

# Check the outer runner too. Supply only stub tools and an empty Bazel
# universe. A non-verify stage returning 4 must not count as a window stop.
# The stub editor reports Swift: check.zsh must ask verify.zsh for it, and a
# legacy request would stop on the mismatch.
cp $here/../check.zsh $root/tools/
touch $root/tools/check_docs.py
print 'import os, sys; sys.exit(int(os.getenv("STRESS_EXIT", "0")))' > $root/tools/check_textedit_stress.py
for example in check_docs_test check_operations_test check_pr_results_test check_textedit_stress_test; do
  print 'import unittest
class Fixture(unittest.TestCase):
    def test_example(self): pass' > $root/tools/$example.py
done
touch $root/tools/{check_state,check_state_test,check_input,check_launch,check_closed_state,check_input_test,check_selection_test,check_swiftlint,check_swiftlint_test}.zsh
mkdir -p $root/tools/titiq_vm $root/bin
mkdir -p $root/src/mac
for stub in $root/bin/{swiftlint,buildifier,tart} \
    $root/tools/titiq_vm/{setup,trace_words}_test.zsh $root/src/mac/postflight_titiq_session_test.zsh; do
  print '#!/bin/sh\nexit 0' > $stub
  chmod +x $stub
done
mkdir -p $root/tools/titiq_eval
touch $root/tools/titiq_eval/learning_test.py
print '[[ $1 == main ]] || exit 2
exit ${QUALITY_EXIT:-0}' > $root/tools/titiq_eval/check.zsh
touch $verify/{session_matrix_test.py,run_lock_test.zsh,verify_test.zsh}
touch $root/src/mac/{preflight_titiq_release_test,check_package_names_test}.py
print '#!/bin/sh\nexit ${XCTEST_EXIT:-0}' > $root/tools/titiq_vm/xctests_test.zsh
print '#!/bin/sh\necho VM_CALLED' > $root/tools/titiq_vm/e2e_textedit.zsh
chmod +x $root/tools/titiq_vm/{xctests_test,e2e_textedit}.zsh
git -C $root init -q
check_outer() {
  local name=outer-editor-$1-xctest-${XCTEST_EXIT:-0}-stress-${STRESS_EXIT:-0} rc=0
  PATH=$root/bin:/usr/bin:/bin EDITOR_EXIT=$1 MARKER=no TEST_INPUT=swift \
    zsh -f $root/tools/check.zsh --all >$root/log 2>&1 || rc=$?
  [[ $rc = $2 ]] || fail "exit $rc, expected $2"
  local outcome=PASS
  [[ ${QUALITY_EXIT:-0} == 0 ]] || outcome=FAIL
  grep -q "^$outcome Conversion quality and C++ checks" $root/log || fail 'missing quality status'
  outcome=PASS
  [[ ${STRESS_EXIT:-0} == 0 ]] || outcome=FAIL
  grep -q "^$outcome TextEdit stress comparison" $root/log || fail 'missing stress status'
  [[ $(grep -c '^VM_CALLED' $root/log) = $3 ]] || fail 'VM calls'
  print "PASS $name"
}
check_outer 4 4 0
check_outer 1 1 1
check_outer 0 0 1
XCTEST_EXIT=4 check_outer 0 1 1
QUALITY_EXIT=1 check_outer 0 1 1
QUALITY_EXIT=2 check_outer 0 1 1
STRESS_EXIT=1 check_outer 0 1 1
