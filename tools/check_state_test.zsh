#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Exercise both the reference tree and uncommitted changes without building an app.
emulate -L zsh
setopt err_exit no_unset pipe_fail
root=$(mktemp -d -t titiq_state_test)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{tools,src/tests}
cp "${0:A:h}"/check_state.{zsh,swift} "$root/tools/"
cd "$root"
git init -q
cat > src/State.swift <<'SWIFT'
final class Executor { func run() {} }
final class Core {
    private var state = EditState()
    func enterRecovery() { state.stage = .ready(.recovering(mark)) }
    func activate() { self.state.stage = .ready(.recovering(old)) }
    func complete() { state.candidates = .shown(list, reply) }
    func ordinary() {
        let report = field.observe(input, config: config, selection: selection)
        guard let text = report.text, report.isCurrent else { return }
        field.write(text, selection: selection, config: config, current: report.isCurrent)
    }
}
SWIFT
git add src
tree=$(git write-tree)
base=$(print 'state fixture' | git -c user.name=test -c user.email=test@example.invalid commit-tree "$tree")
git update-ref HEAD "$base"
check() {
  local rc=0
  zsh -f tools/check_state.zsh HEAD >output 2>&1 || rc=$?
  if (( rc != $1 )); then cat output >&2; exit 1; fi
  shift
  for expected in "$@"; do
    grep -Fq "$expected" output || { cat output >&2; print -u2 "missing $expected"; exit 1; }
  done
}
cat >>src/State.swift <<'SWIFT'
extension Core {
    var projected: Bool { true }
    func harmless() {
        var local = false
        run.callback = { [weak run] in run?.finish() }
        // state.candidates = .shown(list, reply)
        let example = "state.stage = .ready(.recovering(mark))"
    }
}
SWIFT
check 0 '0 error(s), 0 item(s)'
cat >src/tests/Script.swift <<'SWIFT'
final class Rig {
    var timer: Timer?
    func script() {
        run.script = Script(callback: hook.map { call in { call(run) } })
    }
}
SWIFT
cat >>src/State.swift <<'SWIFT'
final class SettingsStore {
    private var appliedStartup = false
    static var instance = false { didSet { update() } }
}
SWIFT
sed -n '/func ordinary/,/^    }/p' src/State.swift | sed 's/ordinary/copied/' > src/Copy.swift
check 0 'possible-cycle' 'stored-state src/State.swift SettingsStore appliedStartup' 'shared-state' \
  'duplicate-body' '4 item(s)'
cat >>src/State.swift <<'SWIFT'
extension Core {
    func anotherWriter() {
        self.state.stage = .ready(
            .recovering(mark))
        state.candidates = .shown(list, reply)
    }
}
SWIFT
check 1 'enter recovery through Core.enterRecovery' 'only Core.complete' 'state-write' '2 error(s)'
cat >>src/State.swift <<'SWIFT'
extension Executor { func run(later: Bool) {} }
extension Core {
    func bypass() {
        state.stage = (EditStage.ready(EditPhase.recovering(mark)))
        state.candidates = (CandidateDisplay.shown(list, reply))
    }
}
SWIFT
check 1 'keep a single Executor.run' '5 error(s)'
cat >>src/State.swift <<'SWIFT'
extension Core {
    func fresh() { self.state = EditState(mode: mode) }
    func mutateFields() { mutate(&state.candidates, &self.state.stage, &state) }
}
SWIFT
check 1 '5 error(s)' 'Core.fresh state' 'Core.mutateFields state.candidates' 'Core.mutateFields state.stage'
grep -q 'Core.mutateFields state$' output
cat >>src/State.swift <<'SWIFT'
extension Core {
    func badRestore() { state = saved }
    func fallback() { self.state = EditState(mode: mode) ?? saved }
}
SWIFT
check 1 '7 error(s)' 'never restore a saved Core.state' 'Core.badRestore state'
print 'func broken(' > src/Broken.swift
check 1 'cannot parse Swift source'
mv src/State.swift outside
rm src/Broken.swift
check 1 'missing Executor.run'
mv src absent
check 1 'no Swift sources'
print 'PASS state lint: boundaries, changes, copies, captures and invalid source'
