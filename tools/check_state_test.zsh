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
cp "${0:A:h}/check_state_proofs.swift" "${0:A:h}/check_learning.py" "$root/tools/"
mkdir "$root/src/session"
cp "${0:A:h:h}/src/session/session.cc" "$root/src/session/"
python3 -B "${0:A:h}/check_learning_test.py"
cd "$root"
git init -q
cat > src/State.swift <<'SWIFT'
final class Executor {
    func run() {}
    func execute() {
        host.startTimer(after: delay) { [weak self, weak host] in
            guard let self, let host, let current = client,
                  core.owner == token.owner, host.holds(current) else { return }
            self.run(.correctionDue(token, id), current)
        }
    }
}
final class Core {
    private var state = EditState()
    func enterRecovery() {
        state.stage = .ready(.recovering(mark))
        self.stageCandidates(nil)
        reservation = nil
    }
    func reserve() { reservation = (id, callback, due, edit) }
    func stageCandidates(_ reply: Reply?) { state.candidates = .staged(previous: nil, next: reply) }
    func requestCandidates() { state.candidates = .requested(list, reply) }
    func withdrawCandidates() { state.candidates = nil }
    func activate() { self.state.stage = .ready(.recovering(old)) }
    func leaveOwner() {
        if case .shown(let list, let reply) = state.candidates { state.candidates = .requested(list, reply) }
    }
    func complete() {
        switch result {
        case .presentingCandidates(let id):
            if case .presented(_, true) = event, case .requested(let list, let reply) = state.candidates,
               list == id { state.candidates = .shown(list, reply) }
        }
    }
    func reduce() {
        switch event {
        case .correctionDue(let token, let id):
            guard active, owner == token.owner,
                  let pending = currentReservation, pending.id == id else { return .idle }
        }
    }
    func advanceContext() {
        expireUndo()
        revision &+= 1
    }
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
# #340: Removing, conditionally executing or repeating cleanup is unsafe.
cp src/State.swift clean
# #342: all five regressions previously passed. Demand a distinct diagnostic
# for each, so a parse failure or a different rule cannot satisfy the test.
sed -e '/if case .shown(let list/d' \
    -e 's/presented(_, true)/presented(_, false)/' \
    -e 's/, pending.id == id//' \
    -e 's/core.owner == token.owner, //' \
    -e 's/expireUndo()/if ready { expireUndo() }/' clean >src/State.swift
check 1 '5 error(s)' 'retire the shown list' 'require success and the requested list ID' \
  'match the current correction reservation' 'check timer ownership' 'expire text Undo'
sed 's/state.candidates = .shown(list, reply) }/state.candidates = .shown(list, reply) } else { state.candidates = .shown(old, stale) }/' clean >src/State.swift
check 1 '1 error(s)' 'change candidate state only through its transition'
sed '/reservation = nil/d' clean >src/State.swift
check 1 'exactly one unconditional reservation=nil'
sed 's/self.stageCandidates(nil)/if visible { stageCandidates(nil) }/' clean >src/State.swift
check 1 'exactly one unconditional stageCandidates(nil)'
sed 's/reservation = nil/reservation = nil; reservation = nil/' clean >src/State.swift
check 1 'exactly one unconditional reservation=nil'
cp clean src/State.swift
cat >>src/State.swift <<'SWIFT'
extension Core {
    func bypassHost() {
        state.candidates = saved
        self.reservation = next
        state.reservation = nil
        reservation?.id = old
        self.state.reservation?.due = due
        Timer.scheduledTimer()
        _ = HostAdapter()
        let client: MozcLink
        _ = IsSecureEventInputEnabled()
    }
}
SWIFT
check 1 'change candidate state' 'create a timer only' 'use Core.reservation' \
  'instead of using Timer' 'instead of using HostAdapter' 'instead of using MozcLink' \
  'instead of using IsSecureEventInputEnabled' 'replace a reservation as a whole' '9 error(s)'
mv clean src/State.swift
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
    #if DEBUG
    var debugOnly = 0
    #endif
    var live: Set<Int> {
        var scratch = Set<Int>()
        scratch.insert(1)
        return scratch
    }
    var spelled: Int {
        get { var total = 0; total += 1; return total }
    }
    let built = { () -> Int in var seed = 0; seed += 1; return seed }()
    subscript(index: Int) -> Int { var slot = index; slot += 1; return slot }
    init() { var setup = 0; setup += 1 }
    func make() {
        final class Nested { var held = 0 }
        #if DEBUG
        var probe = 0
        probe += 1
        #endif
    }
}
#if DEBUG
var debugSwitch = false
#endif
SWIFT
sed -n '/func ordinary/,/^    }/p' src/State.swift | sed 's/ordinary/copied/' > src/Copy.swift
# #363: state is decided by where a var is declared. Members (also under #if
# and in a type nested in a function) and vars at the top of the file (also
# under #if) are state; locals of a getter, implicit or spelled, of an init, a
# subscript, a closure or a function (also under #if) are not.
check 0 'possible-cycle' 'stored-state src/State.swift SettingsStore appliedStartup' 'shared-state' \
  'stored-state src/State.swift SettingsStore debugOnly' 'stored-state src/State.swift Nested held' \
  'debugSwitch' 'duplicate-body' '7 item(s)'
if grep -Eq 'scratch|total|setup|seed|slot|probe' output; then cat output >&2; print -u2 'a local reported as state'; exit 1; fi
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
    func explicitInit() { state = EditState.init(mode: mode) }
    func mutateFields() { mutate(&state.candidates, &self.state.stage, &state) }
}
SWIFT
check 1 '5 error(s)' 'Core.fresh state' 'Core.explicitInit state' 'Core.mutateFields state.candidates' 'Core.mutateFields state.stage'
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
