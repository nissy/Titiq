#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Exercise the same payload checks used for a signed package.
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
source "$here/rinna_model.zsh"
tmp=$(mktemp -d -t titiq_rinna)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/models" "$tmp/licenses"
cp "$here/licenses/"{rinna-MIT.txt,THIRD_PARTY_NOTICES.md} "$tmp/licenses/"
model=$tmp/models/$RINNA_FILE
reject() {
  if verify_rinna_payload "$tmp" "$here/licenses" 2>/dev/null; then
    print -u2 "Accepted invalid rinna payload: $1"
    exit 1
  fi
}
reject missing
if copy_staged_rinna "$tmp" "$tmp" required 2>/dev/null; then
  print -u2 "Quality comparison accepted a missing rinna model"
  exit 1
fi
copy_staged_rinna "$tmp" "$tmp" optional
ln -s "$here/models/$RINNA_FILE" "$model"
reject symlink
unlink "$model"
print corrupt > "$model"
reject wrong-model
copy_staged_rinna "$here" "$tmp"
verify_rinna_payload "$tmp" "$here/licenses"
for name in rinna-MIT.txt THIRD_PARTY_NOTICES.md; do
  mv "$tmp/licenses/$name" "$tmp/backup"
  reject "missing $name"
  print corrupt > "$tmp/licenses/$name"
  reject "changed $name"
  mv "$tmp/backup" "$tmp/licenses/$name"
done
verify_rinna_payload "$tmp" "$here/licenses"
print 'PASS rinna model and notices'
