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
#   verify.zsh --no-build --swift-candidate-entry=<reviewed-receipt.json>
#   verify.zsh --manual[=name=0,name=1] [--no-build]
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
readonly KEEP_RUNS=5
readonly KEEP_FAILED_RUNS=20 FAILURES_MAX_MB=1024

die() { print -u2 -- "verify: $*"; exit 2; }
hold_entry() {
  local message="HOLD_ENTRY: $*"
  print -u2 -- "$message"
  [[ -z ${summary:-} ]] || print -r -- "$message" >> "$summary"
  exit 3
}

build=1 only= run_session=1 run_editor=1 jobs=1 manual=0 manual_config=
swift_candidate=0 swift_receipt= summary=
session_file=$HERE/scenarios/session.json
editor_file=$HERE/scenarios/editor.json
bazel_args=()
for arg in "$@"; do
  case $arg in
    --no-build) build=0 ;;
    --swift-candidate-entry|--swift-candidate-entry=*)
      (( ! swift_candidate )) || hold_entry "two Swift entry receipts"
      swift_candidate=1
      if [[ $arg == *=* ]]; then swift_receipt=${arg#*=}; fi
      ;;
    --only=*) only=${arg#--only=} ;;
    --session-only) run_editor=0 ;;
    --editor-only) run_session=0 ;;
    --session=*) session_file=${arg#--session=} ;;
    --editor=*) editor_file=${arg#--editor=} ;;
    --jobs=*) jobs=${arg#--jobs=} ;;
    --manual) manual=1 ;;
    --manual=*) manual=1 manual_config=${arg#--manual=} ;;
    -h|--help) sed -n '2,44p' $0; exit 0 ;;
    *) bazel_args+=$arg ;;
  esac
done
if (( swift_candidate )); then
  [[ -n $swift_receipt && ${TITIQ_SWIFT_ENTRY_RECEIPT_SHA256:-} != "" &&
      ${TITIQ_VERIFY_OUTPUT_BASE:-} == /* ]] ||
    hold_entry "a reviewed receipt SHA and explicit verifier output are required"
  (( ! build && ! manual && run_session && run_editor && ! ${#bazel_args} )) &&
    [[ $jobs == 1 && -z $only && $session_file == $HERE/scenarios/session.json && $editor_file == $HERE/scenarios/editor.json ]] ||
    hold_entry "Swift candidate mode accepts only the unchanged full prebuilt verifier"
  [[ -z ${TITIQ_VERIFY_ZENZ_SLOT:-} && -z ${TITIQ_VERIFY_ZENZ_SCORER:-} &&
      -z ${TITIQ_VERIFY_SWIFT_SCORER_SHA256:-} ]] ||
    hold_entry "the approved run must own verifier scorer selection"
  swift_receipt=${swift_receipt:a}
fi
[[ $jobs == [1-8] ]] || die "--jobs must be 1 to 8"
(( manual )) && run_session=0
session_file=${session_file:A}
editor_file=${editor_file:A}

# The same search as tools/check.zsh: python3.12 first, because the system
# python3 can be old.
python=
for p in $HOME/.local/bin/python3.12 ${commands[python3.12]:-} ${commands[python3]:-}; do
  [[ -x $p ]] && { python=$p; break; }
done
if [[ -z $python ]]; then
  (( ! swift_candidate )) || hold_entry "the Swift entry verifier requires Python"
  die "python3 not found"
fi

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

output_base=${TITIQ_VERIFY_OUTPUT_BASE:-}
if (( swift_candidate )); then
  # Bind the approved output base before validating it or creating run output.
  output_base=${output_base:A}
else
  cd $SRC_DIR
  bazel=${BAZEL:-$(command -v bazelisk || command -v bazel || true)}
  [[ -n $bazel ]] || die "set BAZEL to the bazel binary"
  # A separate output base: the --define below is part of the build options,
  # and building with it in the default output base would discard the analysis
  # cache of every ordinary build and test (and back again).
  if [[ -z $output_base ]]; then
    output_base=$("$bazel" ${=BAZEL_STARTUP_ARGS:-} info output_base 2>/dev/null) ||
      die "cannot get the Bazel output base; set TITIQ_VERIFY_OUTPUT_BASE"
    output_base=$output_base-verify
  fi
fi
# The convenience symlinks go into the output base itself, so src/bazel-bin
# keeps pointing at the ordinary build.
readonly BIN=$output_base/verify-bin
if (( build )); then
  # TITIQ_VERIFY_INSTANCE keeps every name the checkers could share with the
  # installed IME (profile, logs, Zenz and dictionary cost sockets) apart.
  "$bazel" ${=BAZEL_STARTUP_ARGS:-} --output_base=$output_base build \
    -c opt --config=oss_macos --define=TITIQ_VERIFY_INSTANCE=1 \
    --symlink_prefix=$output_base/verify- \
    --output_filter=DONT_MATCH_ANYTHING $bazel_args \
    //session:session_handler_main //mac:live_editor_qa \
    //zenz_scorer:titiq_zenz_scorer
fi
typeset -a scorer_pins session_pins
scorer_pins=()
session_pins=()
swift_entry_binding() {
  "$python" -I "$HERE/swift_entry_gate.py" --repo=${HERE:h:h} \
    --output="$output_base" --receipt="$swift_receipt" --receipt-sha="$TITIQ_SWIFT_ENTRY_RECEIPT_SHA256"
}
check_pin() {
  "$python" -I "$HERE/swift_entry_gate.py" --check-pin "$1" "$2" ||
    hold_entry "a previously pinned verifier file changed before use"
}
if (( swift_candidate )); then
  # Gate before taking the checker lock, selecting Bazel, or starting any check.
  binding=$(swift_entry_binding) || hold_entry "no reviewed Swift execution entry"
  IFS=$'\t' read -r editor editor_sha session session_sha scorer scorer_sha model_sha <<< "$binding" ||
    hold_entry "no executable binding"
  [[ $editor == /* && $session == /* && $scorer == /* && -n $editor_sha &&
      -n $session_sha && -n $scorer_sha && -n $model_sha ]] || hold_entry "incomplete executable binding"
  readonly EDITOR_BIN=$editor SESSION_BIN=$session SCORER_BIN=$scorer
  readonly SWIFT_EDITOR_SHA=$editor_sha SWIFT_SESSION_SHA=$session_sha SWIFT_SCORER_SHA=$scorer_sha
  readonly SWIFT_MODEL_SHA=$model_sha
  scorer_pins=(--editor-sha256="$SWIFT_EDITOR_SHA" --scorer-sha256="$SWIFT_SCORER_SHA")
  session_pins=(--binary-sha256="$SWIFT_SESSION_SHA" --scorer-sha256="$SWIFT_SCORER_SHA")
  # The future Swift Editor must check its canonical staged Scorer inside
  # its launch path, not trust this environment variable as authorization.
  export TITIQ_VERIFY_SWIFT_SCORER_SHA256=$SWIFT_SCORER_SHA
  cd $SRC_DIR
else
  readonly EDITOR_BIN=$BIN/mac/live_editor_qa SESSION_BIN=$BIN/session/session_handler_main
  readonly SCORER_BIN=$BIN/zenz_scorer/titiq_zenz_scorer
  [[ -x $SESSION_BIN && -x $EDITOR_BIN ]] ||
    die "checkers not built in $output_base; run without --no-build"
fi

# One run of the checkers at a time, this script's and compare.zsh's: they
# share the Zenz and dictionary cost sockets. Building above does not need it.
source $HERE/run_lock.zsh
# --manual takes it too: its Zenz uses the same socket.
lock_name=verify
(( manual )) && lock_name='verify --manual'
take_checker_lock $lock_name ${HERE:h:h} || exit 2
if (( swift_candidate )); then
  [[ $(swift_entry_binding) == "$binding" ]] || hold_entry "verified executable binding changed while waiting"
  # Each approved Swift invocation has its own fresh, private output root.
  # The legacy latest link, failures archive and retention are never visited.
  candidate_out_root=$(mktemp -d "$output_base/swift-candidate-run.XXXXXXXX") ||
    hold_entry "could not allocate a private Swift run output"
  [[ -d $candidate_out_root && ! -L $candidate_out_root &&
     ${candidate_out_root:h} == "$output_base" ]] ||
    hold_entry "Swift run output is outside the verified output base"
  readonly OUT_ROOT=$candidate_out_root
else
  readonly OUT_ROOT=$HERE/out
fi
readonly FAILURES=$OUT_ROOT/failures

RUN=$(create_checker_run "$OUT_ROOT") || exit 2
readonly RUN

rc=0
summary=$RUN/summary.txt
{
  print "Titiq pre-install check  $(date '+%Y-%m-%d %H:%M')"
  print "tree: $(git -C $SRC_DIR rev-parse --short HEAD 2>/dev/null)$(git -C $SRC_DIR diff --quiet HEAD 2>/dev/null || print ' + uncommitted changes')"
  print
} > $summary
if (( swift_candidate )); then
  print -r -- "VERIFIED_ENTRY editor_sha256=$SWIFT_EDITOR_SHA session_sha256=$SWIFT_SESSION_SHA scorer_sha256=$SWIFT_SCORER_SHA receipt_sha256=$TITIQ_SWIFT_ENTRY_RECEIPT_SHA256" |
    tee -a $summary
  print "HOLD_MISSING settings_window: not run by verify; check.zsh --no-vm leaves it unmeasured" | tee -a $summary
  print "HOLD_MISSING native_ime: no installed input source is exercised here" | tee -a $summary
fi

# Zenz scenarios use a runtime staged here from the build output and the
# model in src/mac/installer/zenz_runtime (see its README); nothing installed
# is used. Without the model they are skipped. cp -c clones the large file
# instead of copying it.
zenz_runtime=
readonly ASSETS=$SRC_DIR/mac/installer/zenz_runtime
readonly MODEL=models/zenz-v3.2-small-Q5_K_M.gguf
if (( swift_candidate )) && [[ $SWIFT_MODEL_SHA == "-" || ! -f $ASSETS/$MODEL ]]; then
  print "HOLD_MISSING isolated_model: no reviewed isolated model available; not using a host model" | tee -a $summary
elif [[ -f $ASSETS/$MODEL ]]; then
  [[ -x $SCORER_BIN ]] || die "model staged but checker scorer missing in $BIN; run without --no-build"
  zenz_runtime=$RUN/zenz_runtime
  mkdir -p $zenz_runtime/models
  if (( swift_candidate )); then
    zenz_runtime=${zenz_runtime:A}
    chmod 0700 "$zenz_runtime" "$zenz_runtime/models"
    check_pin "$SCORER_BIN" "$SWIFT_SCORER_SHA"
    model_input=$ASSETS/$MODEL
    check_pin "${model_input:A}" "$SWIFT_MODEL_SHA"
  fi
  cp "$SCORER_BIN" $zenz_runtime/titiq_zenz_scorer
  cp -c $ASSETS/$MODEL $zenz_runtime/models/ 2>/dev/null || cp $ASSETS/$MODEL $zenz_runtime/models/
  if (( swift_candidate )); then
    check_pin "$zenz_runtime/titiq_zenz_scorer" "$SWIFT_SCORER_SHA"
    check_pin "$zenz_runtime/$MODEL" "$SWIFT_MODEL_SHA"
    chmod 0500 "$zenz_runtime/titiq_zenz_scorer"
    chmod 0400 "$zenz_runtime/$MODEL"
    print -r -- "VERIFIED_MODEL model_sha256=$SWIFT_MODEL_SHA staged_scorer_sha256=$SWIFT_SCORER_SHA" | tee -a $summary
  else
    chmod u+w $zenz_runtime/*(.)
  fi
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
  elif (( swift_candidate )) && [[ ${codes[1]:-0} == 3 ]]; then
    hold_entry "Swift editor entry lost before subprocess execution"
  elif (( ${#codes} )); then
    rc=1
  fi
}

if (( run_session )); then
  print "== session scenarios (${session_file:t})" | tee -a $summary
  session_command=("$python" -I "$HERE/session_matrix.py" --binary="$SESSION_BIN" --scenarios="$session_file"
    --out="$RUN/session" ${session_only:+--only=$session_only}
    ${zenz_runtime:+--zenz_runtime=$zenz_runtime} --trace)
  if (( swift_candidate )); then
    check_pin "$SESSION_BIN" "$SWIFT_SESSION_SHA"
    run_editor_check "${session_command[@]}" "${session_pins[@]}"
  else
    "${session_command[@]}" 2>&1 | tee -a $summary || rc=1
  fi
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
  if (( swift_candidate )); then
    check_pin "$EDITOR_BIN" "$SWIFT_EDITOR_SHA"
    [[ -z $zenz_runtime ]] || check_pin "$zenz_runtime/titiq_zenz_scorer" "$SWIFT_SCORER_SHA"
  fi
  print "== LiveEditor scenarios (${editor_file:t})" | tee -a $summary
  run_editor_check $EDITOR_BIN --scenarios=$editor_file --out=$RUN/editor ${editor_only:+--only=$editor_only} \
    --zenz_runtime=$zenz_runtime --jobs=$jobs --trace=1
  print | tee -a $summary
fi

# Recheck after each stage: the lifecycle test itself starts LiveEditor.
full_run_active() {
  [[ -z $only ]] && (( run_session && run_editor && !manual && rc != 4 ))
}
if full_run_active; then
  if (( swift_candidate )); then
    check_pin "$SCORER_BIN" "$SWIFT_SCORER_SHA"
    check_pin "$EDITOR_BIN" "$SWIFT_EDITOR_SHA"
  fi
  print "== Zenz scorer after interruption" | tee -a $summary
  run_editor_check $python -I $HERE/scorer_lifecycle_test.py --editor=$EDITOR_BIN \
    --scorer=$SCORER_BIN "${scorer_pins[@]}"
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
if (( swift_candidate )) && [[ -z $zenz_runtime ]] && full_run_active; then
  print "HOLD_MISSING zenz_scorer_rest: model not available" | tee -a $summary
fi
if [[ -n $zenz_runtime ]] && full_run_active; then
  print "== Zenz scorer at rest" | tee -a $summary
  rest_dir=$(getconf DARWIN_USER_TEMP_DIR)titiq-verify-zenz-9
  # Ctrl+C or an error must not leave the scorer holding slot 9.
  trap 'stop_rest_scorer' EXIT
  trap 'stop_rest_scorer; exit 130' INT
  trap 'stop_rest_scorer; exit 143' TERM
  previous_socket=$(stat -f '%d:%i' $rest_dir/scorer.sock 2>/dev/null || true)
  ready=0
  (( ! swift_candidate )) || check_pin "$zenz_runtime/titiq_zenz_scorer" "$SWIFT_SCORER_SHA"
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

pass=$(grep -c '^PASS ' $summary || true)
fail=$(grep -c '^FAIL ' $summary || true)
other=$(grep -cE '^(KNOWN|FIXED|SKIP) ' $summary || true)
if (( swift_candidate )); then
  missing=$(grep -c '^HOLD_MISSING ' $summary || true)
  print "RESULT $([[ $rc == 0 ]] && print LOCAL_PASS || print FAIL): $pass passed, $fail failed, $other known/fixed/skipped, $missing missing; not a product acceptance" \
    | tee -a $summary
else
  print "RESULT $([[ $rc == 0 ]] && print PASS || print FAIL): $pass passed, $fail failed, $other known/fixed/skipped" \
    | tee -a $summary
fi
print "Results and screenshots: $RUN" | tee -a $summary

# The failed and skipped cases' records outlive the run.
kept=$($python -I $HERE/keep_failures.py --run=$RUN --to=$FAILURES \
  --keep=$KEEP_FAILED_RUNS --max_mb=$FAILURES_MAX_MB) ||
  { print -u2 "verify: could not keep the records of the failed cases"; kept= }
[[ -n $kept ]] && print "Failed and skipped cases, kept apart: $kept" | tee -a $summary

# Only the legacy shared output needs its usual retention. A Swift run is
# kept in its fresh private root and never prunes any previous run.
if (( ! swift_candidate )); then
  runs=($OUT_ROOT/<->-<->(N/On))
  (( ${#runs} > KEEP_RUNS )) && rm -rf -- ${runs[$((KEEP_RUNS + 1)),-1]}
fi
exit $rc
