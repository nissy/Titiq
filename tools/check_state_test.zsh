#!/bin/zsh
# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
# Exercise both the reference tree and uncommitted changes without building an app.
emulate -L zsh
setopt err_exit no_unset pipe_fail
root=$(mktemp -d -t titiq_state_test)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{tools,src/tests}
cp "${0:A:h}"/check_state.{zsh,swift} "${0:A:h}"/check_state_{captures,reviews}.swift "$root/tools/"
cp "${0:A:h}/check_state_proofs.swift" "${0:A:h}/check_state_transitions.swift" "${0:A:h}/check_learning.py" "$root/tools/"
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
            self.run(.addressed(token, .correctionDue(notice)), current)
        }
    }
}
final class EditState {
    private(set) var stage = EditStage.ready(.idle(nil))
    func enterRecovery(_ mark: Mark) { stage = .ready(.recovering(mark)) }
    func restoreInterrupted(_ mark: Mark) { self.stage = .ready(.recovering(mark)) }
}
final class Core {
    private let state: EditState
    func enterRecovery() {
        state.enterRecovery(mark)
        self.stageCandidates(nil)
        reservations.clear()
    }
    func stageCandidates(_ reply: Reply?) { candidates.stage(reply) }
    func withdrawCandidates() { _ = candidates.withdraw() }
    func activate() { self.state.restoreInterrupted(old) }
    func leaveOwner() {
        candidates.leave()
    }
    func reduce() {
        switch event {
        case .addressed(let token, let addressed): return Reduction(self).receive(addressed, token, now)
        }
    }
    struct Reduction: ~Copyable {
        func takeCallback(_ notice: DueNotice, addressedTo token: Token) -> Reply.Callback? {
            guard core.active, core.owner == token.owner, notice.token == token else { return nil }
            return nil
        }
    }
}
extension Core.Reduction {
    func receive() {
        switch addressed {
        case .correctionDue(let notice):
            guard let callback = takeCallback(notice, addressedTo: token) else { return .idle }
        }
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
  zsh -f tools/check_state.zsh "$base" >output 2>&1 || rc=$?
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
        run.callback = { [weak run, weak self] in run?.finish(self) }
        // candidates.leave()
        let example = "state.enterRecovery(mark)"
    }
}
SWIFT
check 0 '0 error(s), 0 item(s)'
# Each of these holds the owner, though a weak capture stands beside it: of
# another name, of the same one, or only in a closure inside.
for closure in '{ [weak self, run] in run.finish(self) }' \
    '{ [weak run, held = run] in held.finish(run) }' \
    '{ later { [weak run, weak self] in run?.finish(self) } }'; do
  print -r -- "func strong() { run.callback = $closure }" >src/Cycle.swift
  check 1 'possible-cycle src/Cycle.swift' '1 item(s) to review'
done
print -r -- 'func weakly() { run.callback = { [weak run] in later { run?.finish() } } }' >src/Cycle.swift
check 0 '0 error(s), 0 item(s)'
rm src/Cycle.swift
# #340: Removing, conditionally executing or repeating cleanup is unsafe.
cp src/State.swift clean
# #342: these regressions previously passed. Demand a distinct diagnostic
# for each, so a parse failure or a different rule cannot satisfy the test.
# Showing a list is closed by its type and receipt (CandidateDisplay, #370);
# expiring Undo with the revision by EditState.advance (#328, #360).
sed -e '/candidates.leave()/d' \
    -e 's/, notice.token == token//' \
    -e 's/return Reduction(self).receive(addressed, token, now)/return Reduction(self).receive(addressed, stale, now)/' \
    -e 's/core.owner == token.owner, //' \
    -e 's/addressedTo: token)/addressedTo: notice.token)/' clean >src/State.swift
check 1 '5 error(s)' 'retire the shown list' \
  'match the correction notice' 'hand an addressed event its own token' \
  'take a correction with the token it was addressed to' \
  'check timer ownership'
# A correction taken under another spelling of its case is no proof at all.
sed 's/case .correctionDue(let notice):/case let .correctionDue(notice):/' clean >src/State.swift
check 1 'missing or duplicate boundary: take a correction with the token'
sed 's/private let state: EditState$/private var state: EditState/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/let state: EditState/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/private let state = EditState()/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/private let state: EditState = Core.shared/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/private static let state: EditState/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/private var (state, other): (EditState, Int)/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/private let `state`: EditState = Core.shared/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/private let state: EditState$/private let `state`: EditState/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.state as'
sed 's/^    func stageCandidates/    func local() { let state = 1; _ = state }\n    func stageCandidates/' clean >src/State.swift
check 0 '0 error(s)'
# #360: the field session and the other records are each the one of their
# kind, made in their declaration.
sed 's/^    private let state: EditState$/&\n    private let session = FieldSession()\n    private let candidates = CandidateDisplay()\n    private let reservations = CallbackReservation()/' clean >src/State.swift
check 0 '0 error(s)'
for declared in 'private var session = FieldSession()' 'let session = FieldSession()' \
    'private let session = FieldSession(Core.shared)' 'private let session: FieldSession = FieldSession()' \
    'private let session = Core.sharedSession' 'private static let session = FieldSession()' \
    'private let `session` = FieldSession.init()'; do
  sed "s/^    private let state: EditState\$/&\n    $declared/" clean >src/State.swift
  check 1 '1 error(s)' 'hold Core.session as `private let session = FieldSession()`'
done
sed 's/^    private let state: EditState$/&\n    private var candidates = CandidateDisplay()/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.candidates as'
sed 's/^    private let state: EditState$/&\n    private var reservations = CallbackReservation()/' clean >src/State.swift
check 1 '1 error(s)' 'hold Core.reservations as'
for spare in 'private let spare = FieldSession()' 'private let spare: FieldSession' \
    'private let draft = EditState(mode: .hiragana)' 'private let other = Optional(CandidateDisplay())'; do
  sed "s/^    private let state: EditState\$/&\n    $spare/" clean >src/State.swift
  check 1 '1 error(s)' 'hold Core.'
done
sed '/reservations.clear()/d' clean >src/State.swift
check 1 'exactly one unconditional reservations.clear()'
sed 's/self.stageCandidates(nil)/if visible { stageCandidates(nil) }/' clean >src/State.swift
check 1 'exactly one unconditional stageCandidates(nil)'
sed 's/reservations.clear()/reservations.clear(); reservations.clear()/' clean >src/State.swift
check 1 'exactly one unconditional reservations.clear()'
# #360: a mark state.retire or state.wrote returns enters recovery at once,
# EditState never enters it by itself, and its stage writes are reviewed.
cp clean src/State.swift
cat >>src/State.swift <<'SWIFT'
extension Core {
    func adopt() { if let mark = state.retire(leaving: true) { enterRecovery(mark) } }
    func wrote() { if let mark = self.state.wrote(write, result) { enterRecovery(mark) } }
}
SWIFT
check 0 '0 error(s)'
for dropped in \
    '_ = state.retire(leaving: true)' \
    'if let mark = state.wrote(write, result) { enterRecovery(mark) } else { reset() }' \
    'if let mark = state.wrote(write, result) { log(mark) }' \
    'if let mark = state.wrote(write, result), ready { enterRecovery(mark) }' \
    'if let other = state.retire(leaving: true) { enterRecovery(other) }'; do
  cp clean src/State.swift
  print -r -- "extension Core { func drop() { $dropped } }" >>src/State.swift
  check 1 'hand the mark of state.' '1 error(s)'
done
cp clean src/State.swift
cat >>src/State.swift <<'SWIFT'
extension EditState {
    func itself() { enterRecovery(mark); self.restoreInterrupted(mark); _ = retire(leaving: true) }
    func reset() { stage = .ready(.idle(nil)) }
}
SWIFT
check 1 'only Core enters recovery' '3 error(s)' 'state-write src/State.swift EditState.reset stage'
cp clean src/State.swift
# #360: an operation's evidence is renewed only at its ends, by a direct
# call on the one receiver each place names; each EditState makes its slot.
cat >>src/State.swift <<'SWIFT'
extension EditState {
    convenience init(fresh: InputMode) { slot = EvidenceSlot(previousMode: fresh) }
    func renewEvidence() { slot.renewEvidence(previousMode: mode) }
    func retire(leaving: Bool) -> Mark? { renewEvidence(); return nil }
    func prepared(_ succeeded: Bool) { if !succeeded { self.renewEvidence() } }
}
extension Core {
    func start() { state.renewEvidence() }
    func finish() { self.state.renewEvidence() }
    func revokePreview() { state.renewEvidence() }
}
SWIFT
check 0 '0 error(s)'
cat >>src/State.swift <<'SWIFT'
extension EditState {
    func forget() { renewEvidence() }
    func renewEvidence(_ other: EditState) { other.slot.renewEvidence(previousMode: mode) }
    func retire() { let later = { self.renewEvidence() }; later() }
    func prepared() { func renewEvidence() { slot.renewEvidence(previousMode: mode) }; renewEvidence() }
    convenience init(shared: EvidenceSlot) { slot = shared }
}
extension Core {
    func midway() { state.renewEvidence() }
    func start(_ other: EditState) { other.renewEvidence() }
    func finish() { let s = state; s.renewEvidence() }
    func revokePreview() { awaitHost(state.renewEvidence) }
    func activate() { (state).renewEvidence() }
}
SWIFT
check 1 '10 error(s)' 'renew the evidence only by a direct call' 'make the EvidenceSlot in EditState.init' \
  '(EditState.forget)' '(EditState.renewEvidence)' '(EditState.retire)' '(EditState)' \
  '(Core.midway)' '(Core.start)' '(Core.finish)' '(Core.revokePreview)' '(Core.activate)'
cp clean src/State.swift
# What runs later or elsewhere, a quoted name, and the declarations. The
# four renewals sit on the 4th to 7th lines of the block.
b=$(wc -l <src/State.swift)
cat >>src/State.swift <<'SWIFT'
final class EditState {
    private let slot: EvidenceSlot = Shared.slot
    var evidence: EditEvidence { Self.cache ?? slot.current }
    var shown: InputMode { get { .hiragana } set { func prepared() { renewEvidence() }; prepared() } }
    deinit { func prepared() { renewEvidence() }; prepared() }
    func retire(_ leaving: Bool) { var later: Void { renewEvidence() }; _ = later }
    func retire(_ leaving: Int) { lazy var later: Void = renewEvidence(); _ = later }
    func read() { let evidence = slot.current; _ = evidence }
    init(mode: InputMode) { `slot` = Shared.slot }
}
extension Core {
    func midway() { state.`renewEvidence`() }
}
SWIFT
check 1 '8 error(s)' 'hold EditState.slot as `private let slot: EvidenceSlot`' \
  'declare EditState.evidence as' 'make the EvidenceSlot in EditState.init' \
  ":$((b + 4)): error: renew" ":$((b + 5)): error: renew" ":$((b + 6)): error: renew" \
  ":$((b + 7)): error: renew" '(Core.midway)'
cp clean src/State.swift
cat >>src/State.swift <<'SWIFT'
extension Core {
    func bypassHost() {
        Timer.scheduledTimer()
        _ = HostAdapter()
        let client: MozcLink
        _ = IsSecureEventInputEnabled()
    }
}
extension Core.Reduction {
    func bypassHostInFlow() { Task {} }
    func bypassQuoted() { `DispatchQueue`.main.async {} }
}
SWIFT
check 1 'instead of using Timer' 'instead of using HostAdapter' 'instead of using MozcLink' \
  'instead of using IsSecureEventInputEnabled' 'instead of using Task' \
  'instead of using DispatchQueue' '6 error(s)'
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
check 1 'possible-cycle' 'stored-state src/State.swift SettingsStore appliedStartup' 'shared-state' \
  'stored-state src/State.swift SettingsStore debugOnly' 'stored-state src/State.swift Nested held' \
  'debugSwitch' 'duplicate-body' '0 error(s), 8 item(s) to review, 0 reviewed' \
  'has no State-Review record'
if grep -Eq 'scratch|total|setup|seed|slot|probe' output; then cat output >&2; print -u2 'a local reported as state'; exit 1; fi

# #363: each finding needs a record in the State-Review trailers of the newest
# commit since the base that has any.
cp -R src saved
ids() { grep -o '\[review [0-9a-f]*\]' output | sed 's/^.review //; s/.$//'; }
review() {   # commit the work tree with one trailer per argument
  local -a body=()
  local record
  for record in "$@"; do body+=("State-Review: $record"); done
  local -a message=(-m 'state change')
  (( ${#body} )) && message+=(-m "${(pj:\n:)body}")
  git add -A src
  git -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty $message
}
review
check 1 'has no State-Review record' '8 item(s) to review, 0 reviewed'
all=(${(f)"$(ids)"})
(( ${#all} == 8 ))
review ${^all}' keep: owned here, expires with the input'
check 0 '0 error(s), 8 item(s) to review, 8 reviewed'
review ${^all[2,-1]}' keep: owned here'
check 1 "finding $all[1] has no State-Review record" '7 reviewed'
review ${^all}' keep: owned here' '0123456789ab keep: another finding'
check 1 'a State-Review record for no finding to review: 0123456789ab'
review "$all[1] owned here" ${^all[2,-1]}' keep: owned here'
check 1 'not as <id> keep: <reason>'
review ${^all}' keep: owned here'
check 0 '8 reviewed'
# A finding fixed after its record: the old set names nothing, a new one
# replaces it.
sed -i '' 's/    private var appliedStartup = false//' src/State.swift
review
check 1 'a State-Review record for no finding to review' '7 item(s) to review'
fixed=(${(f)"$(ids)"})
review ${^fixed}' keep: owned here'
check 0 '7 item(s) to review, 7 reviewed'
# The same finding on other syntax is another finding.
sed -i '' 's/    var debugOnly = 0/    var debugOnly = 1/' src/State.swift
review
check 1 'has no State-Review record' '6 reviewed'
# A new finding after the records, uncommitted and then committed.
review ${^${(f)"$(ids)"}}' keep: owned here'
check 0 '7 reviewed'
current=(${(f)"$(ids)"})
print 'final class Later {' > src/Later.swift && print '    var later = 0' >> src/Later.swift && print '}' >> src/Later.swift
check 1 'stored-state src/Later.swift Later later' 'is not committed' 'has no State-Review record'
later=${${(M)${(f)"$(<output)"}:#*Later later*}##*review }; later=${later%]}
review ${^current}' keep: owned here'
check 1 "finding $later has no State-Review record" '8 item(s) to review, 7 reviewed'
if grep -q 'for no finding' output; then cat output >&2; print -u2 'a stale record beside the new finding'; exit 1; fi
# A record in a commit does not cover a finding still uncommitted.
review ${^current}' keep: owned here' "$later keep: owned here"
print '    var other = 0' >> src/State.swift
check 1 'is not committed'
other=${${(M)${(f)"$(<output)"}:#* other \[review*}##*review }; other=${other%]}
[[ -n $other ]]
records=(${^current}' keep: owned here' "$later keep: owned here" "$other keep: owned here")
git -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m 'records only' \
  -m "${(pj:\n:)${(@)records/#/State-Review: }}"
check 1 "finding $other is not committed" '9 reviewed'
sed -i '' '$d' src/State.swift
# none only when nothing is found.
rm src/Later.swift
review none
check 1 'has no State-Review record'
rm -rf src && cp -R saved src
git update-ref HEAD "$base" && git read-tree "$tree"
rm -rf src
git checkout -q -- src
review none
check 0 '0 item(s) to review, 0 reviewed'
git update-ref HEAD "$base" && git read-tree "$tree"
rm -rf src && cp -R saved src && rm -rf saved
# Findings match the base by their syntax, not by their order (#363).
cp -R src saved
first=$base
cat > src/Probe.swift <<'SWIFT'
extension Core {
    func probe() {
        state.flag = 1
    }
}
SWIFT
review
base=$(git rev-parse HEAD)
check 0 '0 item(s) to review'
perl -0pi -e 's/        state.flag = 1\n/        state.flag = 2\n        state.flag = 1\n/' src/Probe.swift
review
check 1 'Probe.swift:3: warning: state-write' '1 item(s) to review'
added=(${(f)"$(ids)"})
review "$added keep: checked"
check 0 '1 reviewed'
perl -0pi -e 's/state.flag = 2/state.flag = make(dangerous: true)/' src/Probe.swift
review
check 1 'Probe.swift:3: warning: state-write' 'has no State-Review record'
perl -0pi -e 's/state.flag = make\(dangerous: true\)/state.flag = 2/' src/Probe.swift
review "$added keep: checked"
check 0 '1 reviewed'
perl -0pi -e 's/        state.flag = 2\n        state.flag = 1\n/        state.flag = 1\n        state.flag = 2\n/' src/Probe.swift
review
check 0 'Probe.swift:4: warning: state-write' '1 reviewed'
# An inout write rests on what receives it, a macro too.
print 'extension Core { func macro() { #reset(&state.flag) } }' > src/Macro.swift
review
check 1 'Core.macro state.flag' 'has no State-Review record'
review ${^${(f)"$(ids)"}}' keep: checked'
check 0 '2 reviewed'
sed -i '' 's/#reset/#scramble/' src/Macro.swift
review
check 1 'Core.macro state.flag' 'has no State-Review record'
# The macro receives the field: what is around it is not the finding, so the
# record for #reset(&state.flag) still covers it.
print 'extension Core { func macro() { let _ = #reset(&state.flag) + left } }' > src/Macro.swift
review
check 0 '2 reviewed'
sed -i '' 's/+ left/+ right/' src/Macro.swift
review
check 0 '2 reviewed'
# A committed finding hidden only in the work tree.
print 'extension Core { func later() { state.flag = 9 } }' > src/Hidden.swift
review
check 1 'Core.later state.flag' 'has no State-Review record'
rm src/Hidden.swift
check 1 'is committed but changed or gone here'
review
check 0 '2 reviewed'
# A record on a merged branch, newer by date, does not replace the branch's own.
git -c user.name=test -c user.email=test@example.invalid tag own
GIT_COMMITTER_DATE='2030-01-01T00:00:00' git -c user.name=test -c user.email=test@example.invalid \
  commit -q --allow-empty -m 'side' -m 'State-Review: none'
git tag side && git update-ref HEAD own
git -c user.name=test -c user.email=test@example.invalid merge -q --no-ff --no-edit side
check 0 '2 reviewed'
git tag -d own side >/dev/null
# A copied body moved to another file is a finding of its own.
cat > src/Dup.swift <<'SWIFT'
final class Dup {
    func alpha(_ value: Int) -> Int {
        let first = value + 1 + 2 + 3 + 4 + 5
        let second = first * 2 * 3 * 4 * 5 * 6
        let third = second - first - value - 11 - 12 - 13 - 14
        return first + second + third + value + 7 + 8 + 9 + 10
    }
    func beta(_ value: Int) -> Int {
        let first = value + 1 + 2 + 3 + 4 + 5
        let second = first * 2 * 3 * 4 * 5 * 6
        let third = second - first - value - 11 - 12 - 13 - 14
        return first + second + third + value + 7 + 8 + 9 + 10
    }
}
SWIFT
review
check 1 'duplicate-body src/Dup.swift Dup.beta also at'
review ${^${(f)"$(ids)"}}' keep: checked'
check 0 '4 reviewed'
base=$(git rev-parse HEAD)
check 0 '0 item(s) to review'
perl -0pi -e 's/    func beta.*?\n    \}\n//s' src/Dup.swift
sed 's/Dup/Other/; s/alpha/gamma/' src/Dup.swift > src/Other.swift
review
check 1 'duplicate-body src/Other.swift Other.gamma also at' 'has no State-Review record'
base=$first
git update-ref HEAD "$base" && git read-tree "$tree"
rm -rf src && cp -R saved src && rm -rf saved
cat >>src/State.swift <<'SWIFT'
extension EditState {
    func anotherWriter() {
        self.stage = .ready(
            .recovering(mark))
    }
}
extension Core {
    func skipExpiry() { state.enterRecovery(mark) }
    func restoreElsewhere() { self.state.restoreInterrupted(old) }
}
SWIFT
check 1 'enter recovery through Core.enterRecovery' 'only Core.enterRecovery calls state.enterRecovery' \
  'only Core.activate calls state.restoreInterrupted' '3 error(s)'
cat >>src/State.swift <<'SWIFT'
extension Executor { func run(later: Bool) {} }
extension EditState {
    func bypass() {
        stage = (EditStage.ready(EditPhase.recovering(mark)))
    }
}
SWIFT
check 1 'keep a single Executor.run' '5 error(s)'
cat >>src/State.swift <<'SWIFT'
extension Core {
    func fresh() { self.state = EditState(mode: mode) }
    func explicitInit() { state = EditState.init(mode: mode) }
    func mutateFields() { mutate(&state.returnMode, &self.state.stage, &state) }
}
SWIFT
check 1 '5 error(s)' 'Core.fresh state' 'Core.explicitInit state' 'Core.mutateFields state.returnMode' 'Core.mutateFields state.stage'
grep -q 'Core.mutateFields state \[review' output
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
