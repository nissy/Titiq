#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause

# Feed real sources and deliberate boundary violations to the same checker.
emulate -L zsh
setopt err_exit no_unset pipe_fail
readonly here=${0:A:h}
root=$(mktemp -d -t titiq_input_check) || exit 1
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{tools,src/mac}
cp "$here"/check_input.{zsh,swift} "$root/tools/"
cp -R "$here/../src/mac/swift_input" "$root/src/mac/"
cd "$root/src/mac/swift_input"

check() {
  local result=0
  zsh -f "$root/tools/check_input.zsh" > "$root/output" 2>&1 || result=$?
  if (( result != $1 )); then
    cat "$root/output" >&2
    print -u2 "expected exit $1, got $result"
    exit 1
  fi
  shift
  for diagnostic in "$@"; do
    if ! grep -Fq -- "$diagnostic" "$root/output"; then
      cat "$root/output" >&2
      print -u2 "missing diagnostic: $diagnostic"
      exit 1
    fi
  done
}

cat > Example.swift <<'SWIFT'
extension Core {
    // TitiqInsertText and insertText in prose are harmless.
    func example() { _ = self.send(.key, frame); _ = Effect.send(request) }
    var description: String { "setMarkedText, TitiqReadText, issuePermit" }
}
SWIFT
print '/* [client insertText:text]; */ const char *example = "TitiqReadText";' > Example.mm
check 0
cat >> Example.swift <<'SWIFT'
extension MozcLink {
    func draw() {
        let write = TitiqInsertText
        _ = TitiqReadText(client, range, false)
        client.setMarkedText(text)
        _ = send(request, event: key)
        _ = Permit(plan)
    }
}
SWIFT
check 1 'error: TitiqInsertText' 'error: TitiqReadText' 'error: setMarkedText' 'error: send' 'error: Permit'
rm Example.swift
sed -i '' 's/consuming Permit/borrowing Permit/g' HostAdapter.swift
sed -i '' 's/struct Permit: ~Copyable/struct Permit/' InputState.swift
check 1 'with a consuming Permit' 'keep Permit noncopyable'
cp "$here"/../src/mac/swift_input/{HostAdapter,InputState}.swift .
print '[client insertText:text replacementRange:range];' >> Example.mm
check 1 'Example.mm:2: error: extra document access via insertText'
print 'PASS input boundary examples'
