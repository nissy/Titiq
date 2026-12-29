# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Shared by staging, package verification and isolated checkers.
readonly RINNA_FILE=rinna-japanese-gpt2-xsmall-Q8_0.gguf
readonly RINNA_SHA256=781c79ce5cc4a810f0f0c009ef99498d40d7bd88f54f8303b859a614bf3d7492

verify_rinna_model() {
  [[ -f "$1" && ! -L "$1" &&
     $(/usr/bin/shasum -a 256 < "$1" | /usr/bin/awk '{print $1}') == "$RINNA_SHA256" ]] ||
    { print -u2 "Missing or unexpected rinna model: $1"; return 1; }
}

verify_rinna_payload() {
  local runtime=$1 notices=$2 name
  [[ ! -L "$runtime" && ! -L "$runtime/models" && ! -L "$runtime/licenses" ]] || return 1
  verify_rinna_model "$runtime/models/$RINNA_FILE" || return 1
  for name in rinna-MIT.txt THIRD_PARTY_NOTICES.md; do
    [[ -f "$runtime/licenses/$name" && ! -L "$runtime/licenses/$name" ]] &&
      /usr/bin/cmp -s "$runtime/licenses/$name" "$notices/$name" || return 1
  done
}

copy_staged_rinna() {
  local model=$1/models/$RINNA_FILE
  if [[ ${3:-optional} == optional && ! -e "$model" && ! -L "$model" ]]; then
    print -u2 "Zenz only. Run stage_rinna.zsh for additional scoring."
    return 0
  fi
  verify_rinna_model "$model" || return 1
  cp -c "$model" "$2/models/" 2>/dev/null || cp "$model" "$2/models/"
}
