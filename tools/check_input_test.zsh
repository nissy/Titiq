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
cat > Example.swift <<'SWIFT'
// unsafeBitCast in prose is harmless.
extension Core {
    var note: String { "unsafeDowncast" }
    func forge(_ value: AnyObject) {
        _ = unsafeBitCast(value, to: CandidateReceipt.self)
        _ = Swift.unsafeDowncast(value, to: CandidateReceipt.self)
        let cast = `unsafeBitCast`
        typealias Handle = Unmanaged<CandidateReceipt>
#if DEBUG
        _ = Unmanaged<AnyObject>.passUnretained(value)
#endif
        _ = withUnsafeBytes(of: value) { $0.load(as: CandidateReceipt.self) }
        _ = "x".withCString { $0.withMemoryRebound(to: UInt8.self, capacity: 1) { $0.pointee } }
        _ = _unsafeReferenceCast(value, to: CandidateReceipt.self)
        nonisolated(unsafe) var shared = 0
        _ = unsafe shared
    }
}
SWIFT
check 1 'Example.swift:5: error: unsafeBitCast' 'Example.swift:6: error: unsafeDowncast' \
  'Example.swift:7: error: unsafeBitCast' 'Example.swift:8: error: Unmanaged' 'Example.swift:10: error: Unmanaged' \
  'Example.swift:12: error: withUnsafeBytes' 'Example.swift:13: error: withMemoryRebound' \
  'Example.swift:14: error: _unsafeReferenceCast'
if grep -q 'Example.swift:1[56]: error' "$root/output"; then
  cat "$root/output" >&2
  print -u2 "unsafe alone was taken for raw memory"
  exit 1
fi
if grep -q 'Example.swift:[1-3]: error' "$root/output"; then
  cat "$root/output" >&2
  print -u2 "a comment or a string was taken for a cast"
  exit 1
fi
rm Example.swift
sed -i '' 's/consuming Permit/borrowing Permit/g' HostAdapter.swift
sed -i '' 's/struct Permit: ~Copyable/struct Permit/' InputState.swift
check 1 'with a consuming Permit' 'keep Permit noncopyable'
cp "$here"/../src/mac/swift_input/{HostAdapter,InputState}.swift .
print '[client insertText:text replacementRange:range];' >> Example.mm
check 1 'Example.mm:2: error: extra document access via insertText'
print 'PASS input boundary examples'
