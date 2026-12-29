#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Run the default and explicit-off Space checks in an isolated CPU checker, never the installed IME.
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
readonly root=${here:h:h}
readonly zenz=zenz-v3.2-small-Q5_K_M.gguf
readonly assets=$root/src/mac/installer/zenz_runtime
source "$assets/rinna_model.zsh"
readonly base=${TITIQ_ZENZ_TEST_MODEL:-$assets/models/$zenz}
readonly extra=${TITIQ_RINNA_TEST_MODEL:-$assets/models/$RINNA_FILE}
[[ -f $base ]] || { print -u2 "Missing Zenz model: $base"; exit 2; }
verify_rinna_model "$extra" || exit 2
source "$here/run_lock.zsh"
take_checker_lock rinna "$root"
mkdir -p "$here/out"
out=$(mktemp -d "$here/out/rinna.XXXXXXXX")
readonly out
print "Rinna verification: $out"
(
  cd "$root/src"
  bazelisk build --config=oss_macos -c opt --define=TITIQ_VERIFY_INSTANCE=1 \
    //session:session_handler_main //zenz_scorer:titiq_zenz_scorer
)
readonly bin=$root/src/bazel-bin
mkdir -p "$out/runtime/models"
install -m 755 "$bin/zenz_scorer/titiq_zenz_scorer" "$out/runtime/"
cp -c "$base" "$out/runtime/models/$zenz" 2>/dev/null || cp "$base" "$out/runtime/models/$zenz"
cp -c "$extra" "$out/runtime/models/$RINNA_FILE" 2>/dev/null || cp "$extra" "$out/runtime/models/$RINNA_FILE"
export TITIQ_ZENZ_VERIFY_GPU=0 TITIQ_VERIFY_ZENZ_DEVICE=cpu
python3 "$here/session_matrix.py" --binary="$bin/session/session_handler_main" \
  --zenz_runtime="$out/runtime" --scenarios="$here/scenarios/rinna.json" \
  --jobs=1 --trace --out="$out/checks"
