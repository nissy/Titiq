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
else:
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
for arg; do
  case $arg in
    --out=*) out=${arg#--out=} ;;
    --jobs=*) print "EDITOR $arg" ;;
  esac
done
mkdir -p $out/sample.first_try
print initial > $out/sample.first_try/result.log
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

# Check the outer runner too. Supply only stub tools and an empty Bazel
# universe. A non-verify stage returning 4 must not count as a window stop.
cp $here/../check.zsh $root/tools/
touch $root/tools/{check_input,check_input_test,check_selection_test}.zsh
mkdir -p $root/tools/titiq_vm $root/bin
for stub in $root/bin/{swiftlint,buildifier,tart}; do
  print '#!/bin/sh\nexit 0' > $stub
  chmod +x $stub
done
touch $verify/{session_matrix_test.py,run_lock_test.zsh,verify_test.zsh}
print '#!/bin/sh\nexit ${XCTEST_EXIT:-0}' > $root/tools/titiq_vm/xctests_test.zsh
print '#!/bin/sh\necho VM_CALLED' > $root/tools/titiq_vm/e2e_textedit.zsh
chmod +x $root/tools/titiq_vm/{xctests_test,e2e_textedit}.zsh
git -C $root init -q
check_outer() {
  local name=outer-editor-$1-xctest-${XCTEST_EXIT:-0} rc=0
  PATH=$root/bin:/usr/bin:/bin EDITOR_EXIT=$1 MARKER=no \
    zsh -f $root/tools/check.zsh --all >$root/log 2>&1 || rc=$?
  [[ $rc = $2 ]] || fail "exit $rc, expected $2"
  [[ $(grep -c '^VM_CALLED' $root/log) = $3 ]] || fail 'VM calls'
  print "PASS $name"
}
check_outer 4 4 0
check_outer 1 1 1
check_outer 0 0 1
XCTEST_EXIT=4 check_outer 0 1 1
