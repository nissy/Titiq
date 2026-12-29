#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Compares the conversion of two revisions item by item, and says whether the
# candidate can be taken: ADOPT, REVIEW (breaks to read one by one) or HOLD
# (a break of what must keep working). See docs/titiq_evaluation.md.
#
#   compare.zsh <base-ref> <candidate-ref> [--live-editor] [--no-ajimee]
#               [--quality] [--jobs=N] [--no-build] [bazel args...]
#
# The typed items are measured with Zenz off, and again with Zenz on when the
# Zenz model is staged in src/mac/installer/zenz_runtime (see its
# README). Zenz runs one scorer per --jobs slot, on the sockets verify.zsh's
# checkers use, so a run that finds verify.zsh or another compare.zsh measuring
# says so and waits before building (tools/titiq_verify/run_lock.zsh).
# --live-editor also runs verify.zsh's LiveEditor scenarios (editor.json),
#   which opens LiveEditor windows: on a display no screen shows, for a ref
#   whose LiveEditor has one (see docs/titiq_verification.md), else on yours.
#   Both sides must have the Swift input; a ref without it is refused.
# --quality requires the model and also compares learning, retention and ranks.
# --no-ajimee leaves out AJIMEE-Bench, which is fetched (pinned, checked) the
#   first time and kept in ~/Library/Caches/titiq/eval.
# --jobs=N (1 to 8, default 4) runs that many checkers side by side. With Zenz
#   on, more than about half the performance cores makes Zenz time out.
#
# Each revision is checked out, detached, in its own Git worktree under
# ~/Library/Caches/titiq/eval/worktrees (reused, so rebuilds are
# incremental), with the dictionary files this tree generated copied in, so
# both sides use the same ones. The checkers are built as verify.zsh builds
# them (TITIQ_VERIFY_INSTANCE, an empty temporary profile for every run):
# the installed IME, its profile and its learning are never used.
#
# Results: tools/titiq_eval/out/<time>/ (git-ignored, also out/latest),
# report.txt among them. The last 5 runs are kept. The exit status is 0 for
# ADOPT or NO CHANGE, 1 for REVIEW or HOLD, 2 when the comparison failed.

emulate -L zsh
setopt err_exit no_unset pipe_fail

readonly HERE=${0:A:h}
readonly ROOT=${HERE:h:h}
readonly WORK=$HOME/Library/Caches/titiq/eval/worktrees
readonly OUT_ROOT=$HERE/out
readonly KEEP_RUNS=5
readonly GENERATED=src/data/dictionary_koyasi/generated
readonly ASSETS=$ROOT/src/mac/installer/zenz_runtime
readonly MODEL=models/zenz-v3.2-small-Q5_K_M.gguf
# The checker's own commands (SET_PRECEDING_TEXT, WAIT_ZENZ, ...) are taken
# from this tree, so that both revisions are driven alike; the engine is each
# revision's own. These files are test-only.
readonly HARNESS=(src/session/session_handler_tool.h src/session/session_handler_tool.cc)

die() { print -u2 -- "compare: $*"; exit 2; }

refs=() quality=0 live_editor=0 ajimee=1 jobs=4 build=1 bazel_args=()
for arg in "$@"; do
  case $arg in
    --live-editor) live_editor=1 ;;
    --quality) quality=1 ;;
    --no-ajimee) ajimee=0 ;;
    --jobs=*) jobs=${arg#--jobs=} ;;
    --no-build) build=0 ;;
    -h|--help) sed -n '2,33p' $0; exit 0 ;;
    -*) bazel_args+=$arg ;;
    *) refs+=$arg ;;
  esac
done
(( ${#refs} == 2 )) || die "give the base and the candidate revision (see --help)"
[[ $jobs == [1-8] ]] || die "--jobs must be 1 to 8"

python=
for p in $HOME/.local/bin/python3.12 ${commands[python3.12]:-} ${commands[python3]:-}; do
  [[ -x $p ]] && { python=$p; break; }
done
[[ -n $python ]] || die "python3 not found"
bazel=${BAZEL:-$(command -v bazelisk || command -v bazel || true)}
[[ -n $bazel ]] || die "set BAZEL to the bazel binary"
[[ -d $ROOT/$GENERATED ]] || die "$GENERATED is missing: prepare the dictionary first"
zenz=0
if [[ -f $ASSETS/$MODEL ]]; then
  zenz=1
else
  (( quality )) && die "--quality needs the Zenz model"
  print "compare: no Zenz model in $ASSETS: measuring with Zenz off only"
  (( live_editor )) && die "--live-editor needs the Zenz model (see $ASSETS/README.md)"
fi

shas=()
for ref in $refs; do
  shas+=$(git -C $ROOT rev-parse --verify --quiet "$ref^{commit}") || die "unknown revision: $ref"
done

targets=(//session:session_handler_main //converter:quality_regression_main
         //data_manager/oss:mozc_dataset_for_oss)
if (( live_editor )); then
  targets+=(//mac:live_editor_qa)
  # Revisions from before #226 link the Swift input only when asked.
  bazel_args+=(--define=TITIQ_SWIFT_INPUT=1)
fi

# Whether the revision in the worktree $1 has a macOS scorer that still starts
# llama-server behind a guard (before the scorer ran the model in its own
# process).
needs_llama_server() {
  grep -q mozc_zenz_guard_runtime $1/src/mac/installer/zenz_runtime/BUILD.bazel 2>/dev/null
}

# The scorer's name in the revision in the worktree $1 (older revisions call
# it mozcot_zenz_scorer or mozc_zenz_scorer).
scorer_name() {
  local name
  for name in titiq_zenz_scorer mozcot_zenz_scorer; do
    if grep -q "\"$name\"" $1/src/zenz_scorer/BUILD.bazel 2>/dev/null; then
      print $name
      return
    fi
  done
  print mozc_zenz_scorer
}

# Checks out $2 in the worktree $1 and builds the checkers there.
checkout_and_build() {
  local tree=$WORK/$1 sha=$2
  if [[ ! -e $tree/.git ]]; then
    mkdir -p $WORK || return 1
    git -C $ROOT worktree prune || return 1
    git -C $ROOT worktree add --quiet --detach $tree $sha || return 1
  else
    # The worktree belongs to this script: whatever a build left there goes.
    git -C $tree checkout --quiet --force --detach $sha || return 1
    git -C $tree reset --quiet --hard || return 1
  fi
  rm -rf -- $tree/$GENERATED || return 1
  cp -c -R $ROOT/$GENERATED $tree/$GENERATED 2>/dev/null || cp -R $ROOT/$GENERATED $tree/$GENERATED || return 1
  local f
  local -a harness=($HARNESS)
  (( quality )) && harness+=(src/session/session_handler_main.cc)
  for f in $harness; do
    cmp -s $ROOT/$f $tree/$f || cp $ROOT/$f $tree/$f || return 1
  done
  local -a tree_targets=($targets)
  # The measuring tools of this tree run the scorer by Titiq's names (the
  # scorer, its socket and environment), which an older scorer does not use.
  # So a revision from before the rename to Titiq is measured without Zenz,
  # and then both sides are.
  if (( zenz )) && [[ $(scorer_name $tree) != titiq_zenz_scorer ]]; then
    print "== $1 is from before the rename to Titiq: measuring without Zenz"
    (( live_editor )) && die "--live-editor needs a compatible Zenz runtime on both revisions"
    (( quality )) && die "--quality requires a compatible Zenz runtime"
    zenz=0
  fi
  (( zenz )) && tree_targets+=(//zenz_scorer:$(scorer_name $tree))
  (( zenz )) && needs_llama_server $tree && tree_targets+=(//zenz_scorer:mozc_zenz_guard)
  local stamp="$sha ${tree_targets[*]} $(cat ${harness/#/$ROOT/} | shasum | cut -c1-12)"
  if (( ! build )); then
    [[ $(<$WORK/$1.built 2>/dev/null) == "$stamp" ]] ||
      die "$1 was last built for another revision or without these checkers; run without --no-build"
    return 0
  fi
  rm -f $WORK/$1.built || return 1
  # MOZCOT_VERIFY_INSTANCE keeps a revision from before the rename to Titiq
  # away from the installed IME's profile, as TITIQ_VERIFY_INSTANCE does now.
  print "== building $1 ($(git -C $tree log -1 --format='%h %s'))"
  (cd $tree/src && "$bazel" ${=BAZEL_STARTUP_ARGS:-} build \
    -c opt --config=oss_macos --define=TITIQ_VERIFY_INSTANCE=1 \
    --define=MOZCOT_VERIFY_INSTANCE=1 \
    --symlink_prefix=$WORK/$1- --output_filter=DONT_MATCH_ANYTHING $bazel_args $tree_targets) || return 1
  print -r -- "$stamp" > $WORK/$1.built
}

# Copies the Zenz runtime for the binaries in $1, built in the worktree $3,
# into the folder $2. An older revision also needs the guard and llama-server.
stage_zenz() {
  mkdir -p $2/models
  cp $1/zenz_scorer/$(scorer_name $3) $2/
  if needs_llama_server $3; then
    [[ -x $ASSETS/llama-server ]] ||
      die "this revision's scorer needs llama-server in $ASSETS"
    cp $1/zenz_scorer/mozc_zenz_guard $2/
    cp -c $ASSETS/llama-server $2/ 2>/dev/null || cp $ASSETS/llama-server $2/
  fi
  cp -c $ASSETS/$MODEL $2/models/ 2>/dev/null || cp $ASSETS/$MODEL $2/models/
  if [[ -f $3/src/zenz_scorer/rinna_scorer.cc ]]; then
    (
      source "$ASSETS/rinna_model.zsh" || exit 1
      local requirement=optional
      if (( quality )); then
        requirement=required
      fi
      copy_staged_rinna "$ASSETS" "$2" "$requirement"
    ) || die "cannot stage rinna"
  fi
  chmod u+w $2/*(.)
}

# Both binaries and worktrees are shared across checkouts. Hold the
# checker lock from the first checkout through the last measurement.
source $ROOT/tools/titiq_verify/run_lock.zsh
take_checker_lock compare $ROOT || exit 2

checkout_and_build base $shas[1] || die "the base did not build"
checkout_and_build candidate $shas[2] || die "the candidate did not build"
if (( live_editor )); then
  for side in base candidate; do
    # Without this flag the program would not answer; do not start it.
    grep -q print_input $WORK/$side/src/mac/live_editor_qa.mm ||
      die "--live-editor: the $side is from before --print_input and cannot name its input"
    [[ $($WORK/$side-bin/mac/live_editor_qa --print_input=1 2>/dev/null) == swift ]] ||
      die "--live-editor compares the Swift input, which the $side does not have"
  done
fi
# Two Bazel servers are left running otherwise; the caches stay on disk.
for side in base candidate; do
  (cd $WORK/$side/src && "$bazel" ${=BAZEL_STARTUP_ARGS:-} shutdown) || true
done

RUN=$(create_checker_run "$OUT_ROOT") || exit 2
readonly RUN

if (( quality )); then
  $python -I $HERE/quality.py check-tables $WORK/{base,candidate}/tools/titiq_eval/learning.tsv ||
    die "cannot verify the common learning table"
fi
prepare_args=()
(( ajimee )) || prepare_args=(--no-ajimee)
$python -I $HERE/titiq_eval.py prepare --trees=$WORK/base,$WORK/candidate --out=$RUN/inputs \
  $prepare_args || die "preparing the items failed"
for side in base candidate; do
  bin=$WORK/$side-bin
  [[ -x $bin/session/session_handler_main ]] || die "$side is not built; run without --no-build"
  extra=()
  if (( zenz )); then
    stage_zenz $bin $RUN/$side/zenz_runtime $WORK/$side
    if (( quality )); then
      $python -I $HERE/quality.py check-model $RUN/$side/zenz_runtime ||
        die "the staged AI model does not match the runtime lock"
    fi
    extra=(--zenz-runtime=$RUN/$side/zenz_runtime)
    (( live_editor )) && extra+=(--live-editor)
  fi
  print "== measuring $side"
  $python -I $HERE/titiq_eval.py run --inputs=$RUN/inputs --bin=$bin --out=$RUN/$side/results \
    --jobs=$jobs $extra || die "measuring $side failed"
  if (( quality )); then
    $python -I $HERE/quality.py measure $bin/session/session_handler_main \
      $RUN/$side/zenz_runtime $RUN/$side || die "learning measurement failed for $side"
  fi
done

print
rc=0
report_args=()
(( quality )) && report_args+=(--quality)
$python -I $HERE/titiq_eval.py report $report_args --inputs=$RUN/inputs --base=$RUN/base/results \
  --candidate=$RUN/candidate/results --out=$RUN/report.txt \
  --base-name="${refs[1]} (${shas[1][1,10]})" --candidate-name="${refs[2]} (${shas[2][1,10]})" ||
  rc=$?
if [[ -f $RUN/report.txt ]]; then
  print "Report: $RUN/report.txt"
else
  die "the comparison produced no report; see $RUN"
fi

if (( quality && rc < 2 )); then
  quality_rc=0
  $python -I $HERE/quality.py compare $RUN/base $RUN/candidate > $RUN/quality.txt || quality_rc=$?
  cat $RUN/quality.txt
  [[ -s $RUN/quality.txt ]] && (( quality_rc <= 1 )) || die "learning comparison failed"
  (( quality_rc == 0 )) || rc=1
  if (( rc )); then
    print "Combined verdict: review required" | tee -a $RUN/quality.txt
  else
    print "Combined verdict: no blocking regression" | tee -a $RUN/quality.txt
  fi
fi

runs=($OUT_ROOT/<->-<->(N/On))
(( ${#runs} > KEEP_RUNS )) && rm -rf -- ${runs[$((KEEP_RUNS + 1)),-1]}
exit $rc
