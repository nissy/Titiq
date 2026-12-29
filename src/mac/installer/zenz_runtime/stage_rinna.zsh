#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
source "$here/rinna_model.zsh"
(( $# <= 1 )) || { print -u2 "Usage: $0 [local-Q8_0.gguf]"; exit 2; }
readonly destination=$here/models/$RINNA_FILE
mkdir -p "$here/models"
git -C "$here" check-ignore -q "$destination" || exit 1
[[ ! -d "$destination" && ! -L "$destination" ]] || exit 1
tmp=$(mktemp -d "$here/models/.rinna.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
if (( $# )); then
  cp "$1" "$tmp/model"
else
  "${PYTHON:-python3}" -m venv "$tmp/env"
  "$tmp/env/bin/python" -m pip install --only-binary=:all: \
    gguf==0.19.0 numpy==2.3.5 sentencepiece==0.2.1 safetensors==0.7.0
  "$tmp/env/bin/python" "$here/export_rinna.py" "$tmp/model"
fi
verify_rinna_model "$tmp/model"
chmod 0644 "$tmp/model"
mv -f "$tmp/model" "$destination"
print "Staged $destination ($RINNA_SHA256)"
