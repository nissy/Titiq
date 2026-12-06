#!/bin/zsh
# Copyright 2026 Mozcot contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Pre-install check of the macOS IME: builds the checkers, runs the session
# scenarios (conversion logic) and the LiveEditor scenarios (what is shown),
# and prints one summary. Nothing touches the installed IME or its profile:
# every scenario gets an empty temporary profile. See
# docs/mozcot_verification.md.
#
#   verify.zsh [--no-build] [--only=a,b] [--session-only | --editor-only]
#              [--session=<file.json>] [--editor=<file.json>] [bazel args...]
#
# Results: tools/mozcot_verify/out/<time>/ (git-ignored), also reachable as
# tools/mozcot_verify/out/latest. The last 5 runs are kept.
#
# Environment: BAZEL (default: bazelisk or bazel on PATH), BAZEL_STARTUP_ARGS,
# MOZC_QT_PATH (Qt when src/third_party/qt is absent).

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly HERE=${0:A:h}
readonly SRC_DIR=${HERE:h:h}/src
readonly OUT_ROOT=$HERE/out
readonly KEEP_RUNS=5

die() { print -u2 -- "verify: $*"; exit 2; }

build=1 only= run_session=1 run_editor=1
session_file=$HERE/scenarios/session.json
editor_file=$HERE/scenarios/editor.json
bazel_args=()
for arg in "$@"; do
  case $arg in
    --no-build) build=0 ;;
    --only=*) only=${arg#--only=} ;;
    --session-only) run_editor=0 ;;
    --editor-only) run_session=0 ;;
    --session=*) session_file=${arg#--session=} ;;
    --editor=*) editor_file=${arg#--editor=} ;;
    -h|--help) sed -n '2,20p' $0; exit 0 ;;
    *) bazel_args+=$arg ;;
  esac
done
session_file=${session_file:A}
editor_file=${editor_file:A}

cd $SRC_DIR
if (( build )); then
  bazel=${BAZEL:-$(command -v bazelisk || command -v bazel || true)}
  [[ -n $bazel ]] || die "set BAZEL to the bazel binary"
  qt=()
  [[ -n ${MOZC_QT_PATH:-} ]] && qt=(--repo_env=MOZC_QT_PATH="$MOZC_QT_PATH")
  # MOZCOT_VERIFY_INSTANCE keeps every name the checkers could share with the
  # installed IME (profile, logs, Zenz and dictionary cost sockets) apart.
  "$bazel" ${=BAZEL_STARTUP_ARGS:-} build -c opt --config=oss_macos \
    --define=MOZCOT_VERIFY_INSTANCE=1 \
    --output_filter=DONT_MATCH_ANYTHING $qt $bazel_args \
    //session:session_handler_main //mac:live_editor_qa \
    //zenz_scorer:mozc_zenz_scorer //zenz_scorer:mozc_zenz_guard
fi
readonly SESSION_BIN=$SRC_DIR/bazel-bin/session/session_handler_main
readonly EDITOR_BIN=$SRC_DIR/bazel-bin/mac/live_editor_qa
[[ -x $SESSION_BIN && -x $EDITOR_BIN ]] || die "checkers not built; run without --no-build"

mkdir -p $OUT_ROOT
readonly RUN=$OUT_ROOT/$(date +%Y%m%d-%H%M%S)
mkdir $RUN
ln -sfn ${RUN:t} $OUT_ROOT/latest

rc=0
summary=$RUN/summary.txt
{
  print "Mozcot pre-install check  $(date '+%Y-%m-%d %H:%M')"
  print "tree: $(git -C $SRC_DIR rev-parse --short HEAD 2>/dev/null)$(git -C $SRC_DIR diff --quiet HEAD 2>/dev/null || print ' + uncommitted changes')"
  print
} > $summary

if (( run_session )); then
  print "== session scenarios (${session_file:t})" | tee -a $summary
  python3 -I $HERE/session_matrix.py --binary=$SESSION_BIN --scenarios=$session_file \
    --out=$RUN/session ${only:+--only=$only} 2>&1 | tee -a $summary || rc=1
  print | tee -a $summary
fi
if (( run_editor )); then
  # Zenz scenarios use a runtime staged here from the build output and the
  # runtime assets in src/mac/installer/zenz_runtime (see its README); nothing
  # installed is used. Without the assets they are skipped. cp -c clones the
  # large files instead of copying them.
  zenz_runtime=
  readonly ASSETS=$SRC_DIR/mac/installer/zenz_runtime
  readonly MODEL=models/zenz-v3.2-small-Q5_K_M.gguf
  if [[ -x $SRC_DIR/bazel-bin/zenz_scorer/mozc_zenz_scorer && -x $ASSETS/llama-server &&
        -f $ASSETS/$MODEL ]]; then
    zenz_runtime=$RUN/zenz_runtime
    mkdir -p $zenz_runtime/models
    cp $SRC_DIR/bazel-bin/zenz_scorer/{mozc_zenz_scorer,mozc_zenz_guard} $zenz_runtime/
    cp -c $ASSETS/llama-server $zenz_runtime/ 2>/dev/null || cp $ASSETS/llama-server $zenz_runtime/
    cp -c $ASSETS/$MODEL $zenz_runtime/models/ 2>/dev/null || cp $ASSETS/$MODEL $zenz_runtime/models/
    chmod u+w $zenz_runtime/*(.)
  fi
  print "== LiveEditor scenarios (${editor_file:t})" | tee -a $summary
  $EDITOR_BIN --scenarios=$editor_file --out=$RUN/editor ${only:+--only=$only} \
    --zenz_runtime=$zenz_runtime 2>&1 \
    | tee -a $summary || rc=1
  print | tee -a $summary
fi

pass=$(grep -c '^PASS ' $summary || true)
fail=$(grep -c '^FAIL ' $summary || true)
other=$(grep -cE '^(KNOWN|FIXED|SKIP) ' $summary || true)
print "RESULT $([[ $rc == 0 ]] && print PASS || print FAIL): $pass passed, $fail failed, $other known/fixed/skipped" \
  | tee -a $summary
print "Results and screenshots: $RUN" | tee -a $summary

# Keep only the newest runs.
runs=($OUT_ROOT/<->-<->(N/On))
(( ${#runs} > KEEP_RUNS )) && rm -rf -- ${runs[$((KEEP_RUNS + 1)),-1]}
exit $rc
