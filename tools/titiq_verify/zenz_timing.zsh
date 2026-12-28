#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
#
# Compare the same checker, scorer and model on the host and in a fresh VM.
#   zenz_timing.zsh --host|--vm <verify-bin> <new output directory>
# Runs no editor. Each attempt has an empty profile, even with a warm scorer.
emulate -L zsh
setopt err_exit no_unset pipe_fail

die() { print -u2 -- "zenz_timing: $*"; exit 2; }
readonly here=${0:A:h}
readonly model=zenz-v3.2-small-Q5_K_M.gguf
if [[ ${1:-} == --threads ]]; then
  (( $# >= 6 )) || die "usage: $0 --threads <verify-bin> <new dir> <cycles> <screen|confirm> <cpu:444|gpu:444> ..."
  session=${2:A}/session/session_handler_main
  scorer=${2:A}/zenz_scorer/titiq_zenz_scorer
  out=${3:A}
  source $here/run_lock.zsh
  take_checker_lock zenz_threads ${here:h:h}
  mkdir $out
  mkdir -p $out/models
  cp $scorer $out/
  scorer=$out/titiq_zenz_scorer
  cp -c ${here:h:h}/src/mac/installer/zenz_runtime/models/$model $out/models/
elif [[ ${1:-} == --guest && ${TITIQ_VM_PASS:-} == 1 && -n ${TITIQ_VM_OUT:-} ]]; then
  out=$TITIQ_VM_OUT
  session=$PWD/session_handler_main
  scorer=$PWD/titiq_zenz_scorer
  mkdir models
  mv $model models/
  chmod u+x $session $scorer
else
  (( $# == 3 )) && [[ $1 == --host || $1 == --vm ]] ||
    die "usage: $0 --host|--vm <verify-bin> <new output directory>"
  session=${2:A}/session/session_handler_main
  scorer=$here/out/latest/zenz_runtime/titiq_zenz_scorer
  out=${3:A}
  [[ ! -e $out && -x $session && -x $scorer && -f ${scorer:h}/models/$model ]] ||
    die "use a fresh output directory and run verify.zsh --session-only first"
  if [[ $1 == --vm ]]; then
    exec $here/../titiq_vm/run.zsh --wait=510 --out=$out --put=$session \
      --put=$scorer --put=${scorer:h}/models/$model $0 --guest
  fi
  source $here/run_lock.zsh
  take_checker_lock zenz_timing ${here:h:h}
  mkdir -p $out
fi

# Only checker builds understand the private sockets. Never run a release
# binary here, which could talk to the installed IME.
for binary in $session $scorer; do
  LC_ALL=C grep -aqF TITIQ_VERIFY_ZENZ_SLOT $binary || die "not a checker build: $binary"
done
unset TITIQ_VERIFY_ZENZ_DELAY_MSEC TITIQ_VERIFY_ZENZ_ANSWER_WAIT_MSEC \
  TITIQ_ZENZ_VERIFY_REUSE TITIQ_ZENZ_VERIFY_THREADS TITIQ_ZENZ_VERIFY_GPU \
  TITIQ_ZENZ_VERIFY_CPU_THREADS TITIQ_ZENZ_VERIFY_METAL_THREADS
export TITIQ_VERIFY_ZENZ_SCORER=${scorer:A}
sockets=$(getconf DARWIN_USER_TEMP_DIR)
[[ -d $sockets ]] || die "missing private temporary directory"
readonly sockets
if [[ $1 == --threads ]]; then
  python3 -I $here/zenz_threads.py $session $scorer $sockets ${@:4}
  exit
fi
typeset -a workers
stop_scorers() {
  for pid in $workers; do
    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
  done
  workers=()
}
trap stop_scorers EXIT
trap 'exit 130' HUP INT TERM

start_scorer() {
  local slot=$1 socket=$sockets/titiq-verify-zenz-$1/scorer.sock
  local log=$out/$mode-scorer-$slot.log
  local pid
  # A stale socket may remain after a crash. Wait for this scorer to bind.
  local marker=$out/$mode-scorer-$slot.started
  touch $marker
  TITIQ_VERIFY_ZENZ_SLOT=$slot $scorer 2>$log &
  pid=$!
  workers+=($pid)
  for _ in {1..300}; do
    kill -0 $pid 2>/dev/null || break
    if [[ -S $socket && $socket -nt $marker ]] && ! grep -q 'model load failed' $log; then
      return 0
    fi
    sleep 0.1
  done
  die "scorer $slot did not start; see $log"
}

# Use the session's own monotonic clock and count every request, including
# rechecks. A timeout without an answer gives no model decode measurement.
measure() {
  local slot=$1 dir=$out/$mode-$2-$1 verdict=PASS
  mkdir -p $dir/profile
  TITIQ_VERIFY_ZENZ_SLOT=$slot TITIQ_VERIFY_ZENZ_TRACE=$dir/zenz_trace.log \
    $session --test --dictionary=oss --profile=$dir/profile \
      --input=$out/$mode.tsv >$dir/output.txt 2>$dir/stderr.log || verdict=FAIL
  if ! grep -Fq "zenz_live_correction_debug: \"$expected\"" $dir/output.txt; then
    verdict=FAIL
  fi
  awk -v label="$mode $2 $slot" -v verdict=$verdict '
    /verify submit/ { if (!requests++) start = $1 }
    /async response/ { replies++ }
    /scorer verify/ {
      for (i=1; i<=NF; i++) {
        split($i, f, "=")
        if (f[1] == "decode_us") { decoded += f[2]; samples++ }
        if (f[1] == "device") device = f[2]
      }
    }
    /timeout=true|no answer in time|held too long|reason=zenz_async_timeout/ { late = 1; end = $1 }
    /verify done/ { end = $1 }
    END {
      complete = requests && replies == requests && replies == samples && end >= start
      ok = complete && !late && verdict == "PASS"
      elapsed = start && end ? sprintf("%.1f", (end - start) / 1000) : "-"
      decode = samples ? sprintf("%.1f", decoded / 1000) : "-"
      print label, requests+0, replies+0, (device ? device : "-"), decode, elapsed,
            (late ? "timeout" : complete ? "answered" : "incomplete"), verdict
      exit !ok
    }
  ' $dir/zenz_trace.log >$dir/result.txt
}

rc=0
print 'mode load slot requests replies device decode_ms elapsed_ms timing text' >$out/summary.txt
for mode in space live; do
  expected=zenz_verify_space_fixed
  [[ $mode == live ]] && expected=zenz_live_fixed
  {
    print "SET_CONFIG\tuse_live_conversion\t$([[ $mode == live ]] && print true || print false)"
    print 'SET_CONFIG\tuse_zenz_live_correction\ttrue\nDEFER_ZENZ_CALLBACKS\nSEND_KEY\tON'
    print 'SEND_KEYS\tkatagaitai'
    [[ $mode == space ]] && print 'SEND_KEY\tSpace'
    print 'WAIT_ZENZ\t2\nSHOW_OUTPUT\nEXPECT_PREEDIT\t肩が痛い'
    print 'SEND_KEY\tEnter\nEXPECT_RESULT\t肩が痛い'
  } >$out/$mode.tsv
  start_scorer 8
  measure 8 first || rc=1
  measure 8 warm || rc=1
  start_scorer 9
  measure 9 warmup || rc=1
  measure 9 concurrent &
  other=$!
  measure 8 concurrent || rc=1
  wait $other || rc=1
  stop_scorers
  cat $out/$mode-{first-8,warm-8,warmup-9,concurrent-8,concurrent-9}/result.txt >>$out/summary.txt
done
cat $out/summary.txt
exit $rc
