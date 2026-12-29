#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Pre-install check of the macOS IME: builds the checkers, runs the session
# scenarios (conversion logic) and the LiveEditor scenarios (what is shown),
# and prints one summary. Nothing touches the installed IME or its profile:
# every scenario gets an empty temporary profile. See
# docs/titiq_verification.md.
#
#   verify.zsh [--no-build] [--only=a,b] [--session-only | --editor-only]
#              [--session=<file.json>] [--editor=<file.json>] [--jobs=N]
#              [bazel args...]
#   verify.zsh --manual[=name=0,name=1] [--no-build]
#
#   verify.zsh --learning-only   Measure choice retention and interference.
# LiveEditor links the Swift input, as the product does. --no-build refuses an
# executable built before that, which can have the input before it (#226).
#
# --manual opens the LiveEditor for typing by hand instead of running the
# scenarios: the tree's input controller, engine, renderer and Zenz, with an
# empty temporary profile and nothing installed. Zenz is on; the names of a
# scenario's "config" turn things on or off (--manual=zenz=0). Close the
# window or press Cmd-Q to finish.
#
# --jobs=N (1 to 8, default 1) runs up to N LiveEditor scenarios side by side;
# an ordinary failed check gets one retry alone. A window safety failure
# stops all further checks and returns 4 after archiving the results.
#
# Only one run of the checkers (this script's or compare.zsh's) uses the Zenz
# scorer at a time: a run that finds another one says so and waits for it
# after building. See run_lock.zsh.
#
# Results: tools/titiq_verify/out/<time>/ (git-ignored), also reachable as
# tools/titiq_verify/out/latest. The last 5 runs are kept. The records of
# failed and skipped cases (Zenz trace, scorer log, screenshots) are also
# copied to tools/titiq_verify/out/failures/<time>/, which keeps the last 20
# such runs within 1 GB; see keep_failures.py.
#
# --only names are matched against each scenario file; a checker runs only
# when its file has one of them. A name that no file to run has is an error.
#
# The checkers build into their own Bazel output base, next to the default
# one with "-verify" appended, so that the build options they need do not
# throw away the analysis cache of ordinary builds and tests.
#
# Environment: BAZEL (default: bazelisk or bazel on PATH), BAZEL_STARTUP_ARGS,
# TITIQ_VERIFY_OUTPUT_BASE (the output base for the checkers).

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly HERE=${0:A:h}
readonly SRC_DIR=${HERE:h:h}/src
readonly OUT_ROOT=$HERE/out
readonly KEEP_RUNS=5
readonly FAILURES=$OUT_ROOT/failures KEEP_FAILED_RUNS=20 FAILURES_MAX_MB=1024

die() { print -u2 -- "verify: $*"; exit 2; }

learning=0
build=1 only= run_session=1 run_editor=1 jobs=1 manual=0 manual_config=
session_file=$HERE/scenarios/session.json
editor_file=$HERE/scenarios/editor.json
bazel_args=()
for arg in "$@"; do
  case $arg in
    --no-build) build=0 ;;
    --only=*) only=${arg#--only=} ;;
    --learning-only) learning=1 ;;
    --session-only) run_editor=0 ;;
    --editor-only) run_session=0 ;;
    --session=*) session_file=${arg#--session=} ;;
    --editor=*) editor_file=${arg#--editor=} ;;
    --jobs=*) jobs=${arg#--jobs=} ;;
    --manual) manual=1 ;;
    --manual=*) manual=1 manual_config=${arg#--manual=} ;;
    -h|--help) sed -n '2,47p' $0; exit 0 ;;
    *) bazel_args+=$arg ;;
  esac
done
[[ $jobs == [1-8] ]] || die "--jobs must be 1 to 8"
if (( learning )); then
  (( $# == 1 )) || die "use --learning-only on its own"
  run_editor=0
fi
(( manual )) && run_session=0
session_file=${session_file:A}
editor_file=${editor_file:A}

# The same search as tools/check.zsh: python3.12 first, because the system
# python3 can be old.
python=
for p in $HOME/.local/bin/python3.12 ${commands[python3.12]:-} ${commands[python3]:-}; do
  [[ -x $p ]] && { python=$p; break; }
done
[[ -n $python ]] || die "python3 not found"

# Splits the --only names between the two files: each checker gets the names
# its file has (a base name matches all of its variants), and is not run if
# it has none.
session_only= editor_only=
if [[ -n $only ]]; then
  # Prints the names in $2 (comma-separated) that the scenario file $1 has.
  matching() {
    local -a names wanted found
    names=(${(f)"$($python -I $HERE/session_matrix.py --list --scenarios=$1)"}) ||
      die "cannot read $1"
    wanted=(${(s:,:)2})
    local n m
    for n in $wanted; do
      for m in $names; do
        [[ $m == $n || $m == $n.* ]] && { found+=$n; break; }
      done
    done
    print -r -- ${(j:,:)found}
  }
  (( run_session )) && session_only=$(matching $session_file $only)
  (( run_editor )) && editor_only=$(matching $editor_file $only)
  wanted=(${(s:,:)only}) found=(${(s:,:)session_only} ${(s:,:)editor_only})
  unknown=(${wanted:|found})
  (( ${#unknown} )) && die "no scenario matches --only=${(j:,:)unknown}"
  [[ -n $session_only ]] || run_session=0
  [[ -n $editor_only ]] || run_editor=0
fi

(( run_session || run_editor )) || die "no checker selected"
readonly ASSETS=$SRC_DIR/mac/installer/zenz_runtime
readonly MODEL=models/zenz-v3.2-small-Q5_K_M.gguf
# Even without a model, the full run exercises the scorer lifecycle.
with_model=0
[[ -f $ASSETS/$MODEL ]] && with_model=1
(( !learning || with_model )) || die "--learning-only needs the Zenz model in $ASSETS"
full_run=0
[[ -z $only ]] && (( run_session && run_editor )) && full_run=1
targets=()
(( run_session )) && targets+=(//session:session_handler_main)
if (( run_editor )); then
  targets+=(//mac:live_editor_qa)
fi
if (( full_run || with_model )); then
  targets+=(//zenz_scorer:titiq_zenz_scorer)
fi

cd $SRC_DIR
bazel=${BAZEL:-$(command -v bazelisk || command -v bazel || true)}
[[ -n $bazel ]] || die "set BAZEL to the bazel binary"
# A separate output base: the --define below is part of the build options,
# and building with it in the default output base would discard the analysis
# cache of every ordinary build and test (and back again).
output_base=${TITIQ_VERIFY_OUTPUT_BASE:-}
if [[ -z $output_base ]]; then
  output_base=$("$bazel" ${=BAZEL_STARTUP_ARGS:-} info output_base 2>/dev/null) ||
    die "cannot get the Bazel output base; set TITIQ_VERIFY_OUTPUT_BASE"
  output_base=$output_base-verify
fi
# The convenience symlinks go into the output base itself, so src/bazel-bin
# keeps pointing at the ordinary build.
readonly BIN=$output_base/verify-bin
integer build_start=$SECONDS
if (( build )); then
  # TITIQ_VERIFY_INSTANCE keeps every name the checkers could share with the
  # installed IME (profile, logs, Zenz and dictionary cost sockets) apart.
  "$bazel" ${=BAZEL_STARTUP_ARGS:-} --output_base=$output_base build \
    -c opt --config=oss_macos --define=TITIQ_VERIFY_INSTANCE=1 \
    --symlink_prefix=$output_base/verify- \
    --output_filter=DONT_MATCH_ANYTHING $bazel_args "${targets[@]}"
fi
integer build_seconds=$(( SECONDS - build_start ))
readonly SESSION_BIN=$BIN/session/session_handler_main
for target in $targets; do
  relative=${target#//}
  [[ -x $BIN/${relative/:/\/} ]] ||
    die "$target not built in $output_base; run without --no-build"
done

# One run of the checkers at a time, this script's and compare.zsh's: they
# share the Zenz and dictionary cost sockets. Building above does not need it.
source $HERE/run_lock.zsh
# --manual takes it too: its Zenz uses the same socket.
lock_name=verify
(( manual )) && lock_name='verify --manual'
take_checker_lock $lock_name ${HERE:h:h} || exit 2
if [[ -f $ASSETS/$MODEL ]] && (( !with_model )); then
  die "model added during verification setup; rerun to build its scorer"
fi

run_root=$OUT_ROOT
(( learning )) && run_root=$HERE:h/titiq_eval/out/learning
RUN=$(create_checker_run "$run_root") || exit 2
readonly RUN
# A parallel build can relink the Bazel output while this run holds the
# checker lock. Verify and run the same copy, including all child scenarios.
readonly EDITOR_BIN=$RUN/live_editor_qa
if (( run_editor )); then
  cp -c $BIN/mac/live_editor_qa $EDITOR_BIN 2>/dev/null || cp $BIN/mac/live_editor_qa $EDITOR_BIN
  actual=$("$EDITOR_BIN" --print_input=1) || die "cannot identify LiveEditor; rebuild it"
  [[ $actual == swift ]] || die "LiveEditor has the $actual input, not Swift; rebuild it"
fi

rc=0
summary=$RUN/summary.txt
{
  print "Titiq pre-install check  $(date '+%Y-%m-%d %H:%M')"
  print "tree: $(git -C $SRC_DIR rev-parse --short HEAD 2>/dev/null)$(git -C $SRC_DIR diff --quiet HEAD 2>/dev/null || print ' + uncommitted changes')"
  if (( run_editor )); then print "LiveEditor input: $actual"; fi
  if (( build )); then
    print "Build: ${build_seconds}s ($targets)"
  else
    print "Build skipped ($targets)"
  fi
  print
} > $summary
integer check_start=$SECONDS

# Zenz scenarios use a runtime staged here from the build output and the
# model in src/mac/installer/zenz_runtime (see its README); nothing installed
# is used. Without the model they are skipped. cp -c clones the large file
# instead of copying it.
zenz_runtime=
if (( with_model )); then
  zenz_runtime=$RUN/zenz_runtime
  mkdir -p $zenz_runtime/models
  cp $BIN/zenz_scorer/titiq_zenz_scorer $zenz_runtime/
  cp -c $ASSETS/$MODEL $zenz_runtime/models/ 2>/dev/null || cp $ASSETS/$MODEL $zenz_runtime/models/
  if [[ -f $ASSETS/rinna_model.zsh ]]; then
    (
      source "$ASSETS/rinna_model.zsh"
      copy_staged_rinna "$ASSETS" "$zenz_runtime"
    ) || die "cannot stage rinna"
  fi
  chmod u+w $zenz_runtime/*(.)
fi

prune_runs() {
  local -a runs=($run_root/<->-<->(N/On))
  if (( ${#runs} > KEEP_RUNS )); then
    rm -rf -- ${runs[$((KEEP_RUNS + 1)),-1]}
  fi
}

if (( learning )); then
  print "Learning results: $RUN" | tee -a $summary
  $python -I $HERE/../titiq_eval/learning.py "$SESSION_BIN" "$zenz_runtime" "$RUN" 2>&1 |
    tee -a $summary || exit 2
  prune_runs
  exit 0
fi

# LiveEditor can run directly or inside the scorer lifecycle check. A
# safety stop overrides any earlier failure. Do not return early: preserve
# the summary, first attempts and normal run retention even after a stop.
run_editor_check() {
  local -a codes
  "$@" 2>&1 | tee -a $summary || codes=($pipestatus)
  if [[ ${codes[1]:-0} == 4 || -e $RUN/editor/.safety-stop ]]; then
    rc=4
    print "STOP window safety stop; no further checks will run" | tee -a $summary
  elif (( ${#codes} )); then
    rc=1
  fi
}

# A set of scenarios none of which ran (all skipped, or none started) checked
# nothing, so it cannot count as a pass (#313). Count the reports each
# scenario wrote, not the printed lines: PASS, FAIL, KNOWN and FIXED ran;
# SKIP did not. A first try kept for a retry is not counted. $1 names the
# set, $2 is its output directory.
require_a_run() {
  local ran
  ran=$($python -I -c '
import json, sys
from pathlib import Path
print(sum(json.loads(p.read_text()).get("status") in ("PASS", "FAIL", "KNOWN", "FIXED")
          for p in Path(sys.argv[1]).glob("*/result.json")
          if not p.parent.name.endswith(".first_try")))' $2 2>/dev/null) || ran=0
  if (( ran == 0 && rc != 4 )); then
    print "FAIL $1: no scenario ran (all were skipped or none started)" | tee -a $summary
    rc=1
  fi
}

if (( run_session )); then
  print "== session scenarios (${session_file:t})" | tee -a $summary
  $python -I $HERE/session_matrix.py --binary=$SESSION_BIN --scenarios=$session_file \
    --out=$RUN/session ${session_only:+--only=$session_only} \
    ${zenz_runtime:+--zenz_runtime=$zenz_runtime} --trace 2>&1 | tee -a $summary || rc=1
  require_a_run "session scenarios" $RUN/session
  print | tee -a $summary
fi
if (( run_editor )); then
  if (( manual )); then
    print "LiveEditor is open. Close its window or press Cmd-Q to finish."
    $EDITOR_BIN --manual=1 --out=$RUN/manual --zenz_runtime=$zenz_runtime \
      ${manual_config:+--config=$manual_config} 2> $RUN/manual.stderr.log || rc=$?
    print "The keys and the calls the editor received: $RUN/manual/result.log"
    exit $rc
  fi
  print "== LiveEditor scenarios (${editor_file:t})" | tee -a $summary
  run_editor_check $EDITOR_BIN --scenarios=$editor_file --out=$RUN/editor ${editor_only:+--only=$editor_only} \
    --zenz_runtime=$zenz_runtime --jobs=$jobs --trace=1
  require_a_run "LiveEditor scenarios" $RUN/editor
  print | tee -a $summary
fi

# The scenario checker itself: scenarios that would check nothing must fail
# (#313). Whenever every LiveEditor scenario runs, with or without Session.
if (( run_editor && rc != 4 )) && [[ -z $only ]]; then
  print "== LiveEditor scenario mistakes" | tee -a $summary
  run_editor_check $python -I $HERE/scenario_errors_test.py --editor=$EDITOR_BIN
  print | tee -a $summary
fi

# Recheck after each stage: the lifecycle test itself starts LiveEditor.
full_run_active() {
  (( full_run && rc != 4 ))
}
if full_run_active; then
  print "== Zenz scorer after interruption" | tee -a $summary
  run_editor_check $python -I $HERE/scorer_lifecycle_test.py --editor=$EDITOR_BIN \
    --scorer=$BIN/zenz_scorer/titiq_zenz_scorer
fi

# The Zenz scorer at rest, with the model loaded and no request: it should
# hardly run. With Metal residency sets on (see zenz_scorer/main_mac.cc), a
# thread of llama.cpp wakes every 5 ms, about 1,600 context switches in 10 s;
# without it, about 90 (the accept poll wakes every 250 ms). top's idle
# wakeups would not tell: they count only wakeups from an idle CPU, so they
# depend on what else runs. Slot 9 is not one of live_editor_qa's (--jobs is
# at most 8). Only on a full run: not with --only, --session-only,
# --editor-only or --manual.
rest_pid=
stop_rest_scorer() {
  [[ -n $rest_pid ]] || return 0
  kill $rest_pid 2>/dev/null || true
  wait $rest_pid 2>/dev/null || true
  rest_pid=
}
if [[ -n $zenz_runtime ]] && full_run_active; then
  print "== Zenz scorer at rest" | tee -a $summary
  rest_dir=$(getconf DARWIN_USER_TEMP_DIR)titiq-verify-zenz-9
  # Ctrl+C or an error must not leave the scorer holding slot 9.
  trap 'stop_rest_scorer' EXIT
  trap 'stop_rest_scorer; exit 130' INT
  trap 'stop_rest_scorer; exit 143' TERM
  previous_socket=$(stat -f '%d:%i' $rest_dir/scorer.sock 2>/dev/null || true)
  ready=0
  TITIQ_VERIFY_ZENZ_SLOT=9 $zenz_runtime/titiq_zenz_scorer 2> $RUN/scorer_rest.log &
  rest_pid=$!
  for _ in {1..300}; do
    kill -0 $rest_pid 2>/dev/null || break
    if [[ -S $rest_dir/scorer.sock ]] &&
       current_socket=$(stat -f '%d:%i' $rest_dir/scorer.sock 2>/dev/null) &&
       [[ $current_socket != $previous_socket ]]; then
      ready=1
      break
    fi
    sleep 0.1
  done
  if (( !ready )) || ! kill -0 $rest_pid 2>/dev/null; then
    print "FAIL zenz_scorer_rest: the scorer did not start (see $RUN/scorer_rest.log)" | tee -a $summary
    rc=1
  elif grep -q 'model load failed' $RUN/scorer_rest.log; then
    # It still opens the socket, to try again at a request.
    print "FAIL zenz_scorer_rest: the model did not load (see $RUN/scorer_rest.log)" | tee -a $summary
    rc=1
  else
    # The loading threads end within the first seconds.
    sleep 3
    # CSW counts from the start; the two samples are 10 seconds apart.
    rest_counts=($(top -l 2 -s 10 -stats pid,csw -pid $rest_pid | awk -v p=$rest_pid '$1 == p { gsub(/[^0-9]/, "", $2); print $2 }'))
    rest_switches=$(( ${rest_counts[2]:-999999} - ${rest_counts[1]:-0} ))
    if (( rest_switches <= 400 )); then
      print "PASS zenz_scorer_rest: $rest_switches context switches in 10 s" | tee -a $summary
    else
      print "FAIL zenz_scorer_rest: $rest_switches context switches in 10 s (400 at most)" | tee -a $summary
      rc=1
    fi
  fi
  stop_rest_scorer
  trap - EXIT INT TERM
  print | tee -a $summary
fi

print "Checks: $(( SECONDS - check_start ))s" | tee -a $summary
pass=$(grep -c '^PASS ' $summary || true)
fail=$(grep -c '^FAIL ' $summary || true)
other=$(grep -cE '^(KNOWN|FIXED|SKIP) ' $summary || true)
print "RESULT $([[ $rc == 0 ]] && print PASS || print FAIL): $pass passed, $fail failed, $other known/fixed/skipped" \
  | tee -a $summary
print "Results and screenshots: $RUN" | tee -a $summary

# The failed and skipped cases' records outlive the run.
kept=$($python -I $HERE/keep_failures.py --run=$RUN --to=$FAILURES \
  --keep=$KEEP_FAILED_RUNS --max_mb=$FAILURES_MAX_MB) ||
  { print -u2 "verify: could not keep the records of the failed cases"; kept= }
[[ -n $kept ]] && print "Failed and skipped cases, kept apart: $kept" | tee -a $summary

# Keep only the newest runs.
prune_runs
exit $rc
