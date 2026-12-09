#!/bin/zsh
# Stages the pinned Zenz model for the macOS package:
#   models/zenz-v3.2-small-Q5_K_M.gguf
#
#   stage_model.zsh                 downloads the pinned revision
#   stage_model.zsh <file.gguf>     copies a local file
#
# Either way the file must have the pinned SHA-256; nothing else is staged.
# The scorer runs the model in its own process (llama.cpp built by Bazel), so
# the model is the only runtime asset that is not built from source.

set -eu
setopt pipe_fail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

MODEL_REPOSITORY="Miwa-Keita/zenz-v3.2-small-gguf"
MODEL_REVISION="c67e03e07d215c869f591b274c1631170d3e11fe"
MODEL_REMOTE_FILE="ggml-model-Q5_K_M.gguf"
MODEL_OUTPUT_FILE="zenz-v3.2-small-Q5_K_M.gguf"
MODEL_SHA256="29c223d4c23327b80fd13ebb5ab2555057a46317997d5da391584ffbef0db673"
MODEL_URL="https://huggingface.co/${MODEL_REPOSITORY}/resolve/${MODEL_REVISION}/${MODEL_REMOTE_FILE}?download=true"

die() {
  print -u2 -- "ERROR: $*"
  exit 1
}

sha256_file() {
  /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'
}

script_dir="${0:A:h}"
destination="$script_dir/models/$MODEL_OUTPUT_FILE"
source_file="${1:-}"

(( $# <= 1 )) || die "usage: $0 [model.gguf]"

/bin/mkdir -p "$script_dir/models"
temporary="$(/usr/bin/mktemp "$script_dir/models/.stage.XXXXXX")"
trap '/bin/rm -f "$temporary"' EXIT

if [[ -n "$source_file" ]]; then
  [[ -f "$source_file" ]] || die "no such file: $source_file"
  /bin/cp "$source_file" "$temporary"
  echo "Model source = $source_file"
else
  /usr/bin/curl --fail --location --retry 3 --retry-delay 2 \
    --output "$temporary" "$MODEL_URL"
  echo "Model source = $MODEL_REPOSITORY@$MODEL_REVISION"
fi

actual="$(sha256_file "$temporary")"
[[ "$actual" == "$MODEL_SHA256" ]] ||
  die "model SHA-256 mismatch: $actual (expected $MODEL_SHA256)"

/usr/bin/git -C "$script_dir" check-ignore -q "$destination" ||
  die "the staged model would not be ignored by Git: $destination"

/bin/chmod 0644 "$temporary"
/usr/bin/xattr -c "$temporary" 2>/dev/null || true
/bin/mv -f "$temporary" "$destination"
trap - EXIT

echo "Model SHA256 = $actual"
echo "Staged       = $destination"
