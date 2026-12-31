# Checking a macOS change before installing it

This is the check to run before installing a build and using it. It catches
wrong conversions and wrong displays quickly and the same way each time. It is
not the final check: after it passes, install the IME itself and type in real
apps. The final check is that hands-on use.

What it does not cover:

- Real settings and learning: every scenario starts from an empty profile.
- Differences between apps, because the LiveEditor is not a real app.
- How typing feels: delays and flicker.

### What only the VM or real use answers

The Swift LiveEditor runs the real Swift input path in one offscreen editor
with no IMK server, so some answers come only from an installed package. They
are checked together at a milestone in the [VM](titiq_vm.md#run-the-check),
not for each PR. Measure them with the Swift package.
Open items are kept on the issue of that milestone (#297 for 2-C).

- IMK's calls and their order. The checker skips `IMKInputController`'s own
  `activateServer:`, `deactivateServer:` and `setValue:forTag:client:`
  (`TITIQ_VERIFY_INSTANCE` in `swift_input/IMKController.mm`), and only this
  process sends events. Switching fields and apps, the input menu, the
  英数 and かな keys and a second client arrive from macOS only in a real
  session.
- How each app answers. The editor is an `NSTextView`. What TextEdit, Safari
  (textarea and contenteditable) and other apps return for the document,
  `actualRange`, marked and selected ranges, and how they keep a split commit
  or the text after Return, differ by app. Saved text is checked here only in
  the editor; saving in a real app is checked there.
- The candidate window on the screen. The automatic scenarios record the
  renderer commands and stop if any window appears on a display. Typing by
  hand (`--manual`, below) shows the windows, but only next to this editor. Where the window lands next to the
  text, whether it covers the composition, and on which display, are seen only
  on a real screen.
- What macOS owns: installing and registering the input source, the
  permissions, secure input from another app, the layout chosen by
  `overrideKeyboardWithKeyboardNamed:` (a no-op here), and the windows the
  suggestion check looks at (`TitiqSuppressSuggestion` is `NO` here).
- What a field states while secure input is on (#285). The disposable VM
  build made with `build --vm-trace --secure-probe` observes, at the end of an
  activation, a mode request, and a key that finds secure input changed,
  whether any process holds secure input and the client's `supportsProperty:`
  answer for the `'enis'` and `'inis'` TSM document properties (`SecureProbe`
  in `swift_input/Trace.swift`). Only which combinations were seen is kept,
  never how often, and an observation during which secure input changed is
  dropped. They are written as `secure.probe entry=... secure=0|1
  enis=0|1|unknown inis=0|1|unknown` once secure input has ended, so lines seen
  while it was on can appear after a later document's marker: read them per run
  step, not per document. Compare password fields in Safari, Chrome and an
  `NSSecureTextField`, an ordinary field, an ordinary field while a background
  app keeps secure input, `sudo` in Terminal, secure input starting and ending
  in one field, and switching fields while it is on. `entry=mode(...)` shows
  the mode requested, not which input source macOS selected; read that from the
  input menu.
- Opening anything outside the IME. Here every launch is refused (#282). The
  tools, the error dialog and links really opening, and the word passed to the
  word registration, are checked in the installed IME.

## Pull request checklist

Run from the repository root. Substitute the actual remote integration branch
when the target differs from `origin/main`. Read [window safety](#run-it) first.

1. Before review, run `tools/check.zsh --lint-only --base=origin/main`.
   Resolve errors and explain each REVIEW in the PR. For state findings use
   the [required commit trailers](#swift-and-session-state-ownership).
2. After committing, run `python3.12 -B tools/check_pr_results.py --base origin/main`
   in a clean worktree. It pins the target SHA, checks HEAD and the merge base,
   then runs the following stages sequentially. Do not repeat them by hand.

   ```sh
   tools/check.zsh --no-vm --no-verify --base=origin/main
   tools/titiq_verify/verify.zsh --jobs=4
   ```

   Both results count. The first includes [C++ and conversion checks](titiq_evaluation.md#pull-request-checks).
   In the second, confirm
   `LiveEditor input: swift` and the expected Session and editor scenarios.
   Exit 4 is a safety stop, 1 an error, 2 requires review and 0 indicates that
   the recorded evidence passed the automated checks. Inspect individual
   regressions, exclusions and retries before deciding. Documentation REVIEW
   items also yield exit 2. A missing or inconsistent documentation summary
   is an error. Record the two SHAs.
3. Check both GitHub Actions jobs on the latest PR commit. For `main`,
   [buildifier is required and the macOS swiftlint job is advisory](https://github.com/nissy/Titiq/pull/444#issuecomment-7909493519).
   Record any pending or cancelled job separately. Keep the local lint checks
   in steps 1 and 2. Resolve review conversations and compare the target again
   before merging. If either revision changes, reassess coverage.
   Follow the [audit criteria](titiq_quality.md#監査と完了判定).
4. Keep [installed-package checks](#what-only-the-vm-or-real-use-answers) for the
   milestone. Use a fresh VM clone per scenario. On failure, find the first
   divergent trace event and reproduce it in a model to locate the change.
   Only consider another measurement when the model cannot reproduce it.
   Obtain approval before any mid-milestone app or OS measurement.

### Documentation and operations

The macOS lint job and local lint run `tools/check_docs.py` and offline
examples for the three audit scripts. New broken relative Markdown targets
and headings in README, CONTRIBUTING, the PR template and top-level guides
under docs fail the check. Suspect commands and removed test names require review. When no guide changed,
give one reason for related changes. References to a changed file are hints. The scan compares with the
merge base. It does not validate external URLs, all Markdown syntax, the
meaning of a reference or the accuracy of unchanged instructions.

At handoff, after merging and at milestones, fetch the latest main and run
`python3.12 -B tools/check_operations.py` locally with read access to GitHub
Projects through gh. It reads the board, Issues, open PRs and worktrees.
The default checks the current worktree, required fields, Issue status,
blocked work and PR links. For blocked work, write each reason and restart
condition on the same line as its label. Empty labels require review even
when related words appear elsewhere. If either label appears, the other must
also be present. With no labels, the report can only check for keywords. At a milestone or during cleanup, add `--full`
for historical checklists, closed dependencies and all worktrees.
Keep the private report local. Match worktree numbers to `git worktree list`.
ERROR blocks the affected check. REVIEW requires a documented decision,
including checking comments for missing reasons. INFO gives context.
The report makes no edits. A clean directory can still hold ignored files.
Never infer permission to delete a worktree or resume paused work.

## Run it

**Before a full run**, check [window safety](titiq_quality.md#安全停止を検出したら).
With the [#161 fix](https://github.com/nissy/Titiq/issues/161), an automated
LiveEditor run that exits 4 or leaves a `.safety-stop` marker stops the
remaining checks in this invocation. This includes filtered and parallel
runs. The full script skips the scorer restart/lock and idle checks after
a scenario safety stop. If the lock check's own LiveEditor stops for
safety, the idle check is skipped too. The script still records the stop
in `summary.txt`, archives failures and exits 4, even after an earlier
ordinary failure. An ordinary scenario failure alone leaves the following
checks enabled and returns 1. Run `zsh -f tools/titiq_verify/verify_test.zsh`
to exercise these paths with stand-ins and no windows.

In v2.1.0 a safety stop ends the current LiveEditor batch, but the script
returns 1 and can start the checker again in a later stage.
For a revision whose safety is uncertain, isolate the checks in a
disposable Mac VM. Check each result and the LiveEditor output folder
for `.safety-stop` before proceeding. Resolve the cause of any safety
stop before running another check in the same environment.

- In a VM with the build environment, run `verify.zsh` with
  `--session-only` and `--editor-only` separately.
- The [standard VM](titiq_vm.md#run-tests-that-open-windows) has no Xcode.
  Separate guest runs require host-built verification binaries, the
  scenarios, their dependencies and a guest script for
  [run.zsh](../tools/titiq_vm/run.zsh). Record any missing coverage
  and defer the decision if required checks cannot run.

Splitting the run skips the scorer restart and idle checks. Record them
as untested unless verified separately.

For a full Swift run, use the `verify.zsh` command in the
[PR checklist](#pull-request-checklist). LiveEditor always runs the Swift input.

`verify.zsh` builds the two checkers, runs every scenario and ends with one line, for
example `RESULT PASS: 18 passed, 0 failed, 1 known/fixed/skipped`. It exits
with status 0 on success, 1 for ordinary check failures or 4 for a window
safety stop. An out-of-range job count (e.g. `--jobs=0`) or failure to acquire
the checker lock returns 2.
Check the summary for skipped, known or retried scenarios even on success.
A set of scenarios (Session or LiveEditor) none of which ran, because all were
skipped or none started, adds `FAIL <set>: no scenario ran` and exits with
status 1: a run that checked nothing is not a pass (#313). It counts the
scenarios' `result.json` reports, not the printed lines: PASS, FAIL, KNOWN and
FIXED ran, SKIP did not, and a first try kept for a retry is not counted. A
window safety stop keeps status 4 and adds nothing.
Whenever every LiveEditor scenario runs (no `--only`), `scenario_errors_test.py`
also runs the LiveEditor just built on scenarios that would check nothing; each
must fail, and an ordinary one must pass.
It takes about 80 seconds when little has changed. `BAZEL` selects the
Bazel binary and `BAZEL_STARTUP_ARGS` adds startup options.
It runs `session_matrix.py` with `python3.12` if there is one
(`~/.local/bin` first), otherwise `python3`.

The checkers are built in their own Bazel output base: the default one (`bazel
info output_base`) with `-verify` appended, or `TITIQ_VERIFY_OUTPUT_BASE` if
set. Their `--define` (see below) would otherwise discard the analysis cache
of ordinary builds and tests each time the two alternate. The runner builds only the selected
checkers. It also builds the scorer when the model is present or when a
full run checks scorer startup and shutdown. The run summary records the
targets, build time and check time separately. This keeps a second Bazel server running, which uses
its own memory. `src/bazel-bin` is not changed.

| Option | Effect |
| :-- | :-- |
| `--no-build` | Reuse existing binaries in the same output base. Build each selected target after source changes before using this option. |
| `--only=spelling,typo_learning` | Run only these scenarios. A base name includes all of its variants. Each checker gets the names its file has and is not run if it has none; a name that none of the files being run has is an error. |
| `--jobs=4` | Run up to this many LiveEditor scenarios side by side (1 to 8, default 1). For long scenario files such as measurements. Each slot gets its own Zenz scorer. An ordinary failed check gets one retry alone. Its first result stays in `<name>.first_try`. Crashes, missing reports and window safety stops never qualify for retries. Results are printed as scenarios finish. |
| `--session-only`, `--editor-only` | Run one of the two checkers. |
| `--editor=<file.json>`, `--session=<file.json>` | Use another scenario file, for example one in `tools/titiq_verify/local/`. |

A failure prints what was expected and what was seen:

```text
FAIL spelling
    want: committed: text is 会場の雰囲気
    got:  会場の雰囲気会場の雰囲気
```

Results go to `tools/titiq_verify/out/<date-time>/`, and
`tools/titiq_verify/out/latest` points to the newest run. The last 5 runs are
kept. Each run holds:

- `summary.txt`: what the command printed.
- `session/<scenario>/` holds `result.log` and `result.json` with the outcome,
  comparisons and omitted LiveEditor checks. When the session ran, it also
  holds `input.tsv` (the commands sent) and `output.txt` (the raw output).
- `editor/<scenario>/`: `result.log` (each step, what the input controller
  sent to the editor and every check), `result.json`, one PNG per
  `capture` step, and `stderr.log` (what the scenario's process reported).
- For real and scripted Zenz checks, also `zenz_trace.log` beside the result:
  the session's Zenz trace (when each check starts, what it is asked, what
  comes back and what is dropped, with times in microseconds and without the
  typed text). In `editor/<scenario>/`, the LiveEditor adds its own steps
  (`[qa] --- <label>`), checks (`[qa] check #<n> ok|FAIL`, numbered as in
  `result.json`) and editor calls (`[qa] setMarkedText chars=<n>`) on the same
  clock, so they read in one order with Zenz's lines. `scorer.log` is that
  scenario's scorer's stderr; in `session/`, `scorer-<slot>.log` is each
  slot's. Both `verify.zsh` and the timing comparison enable tracing.

The records of failed and skipped cases outlive the last 5 runs: after each
run, `tools/titiq_verify/keep_failures.py` copies them to
`tools/titiq_verify/out/failures/<date-time>/`, with `summary.txt` and
`kept.txt` (why each case was kept), and the command prints that folder. A
case is kept when it failed, crashed, failed side by side before passing
alone (`<name>.first_try`), or was skipped for any reason but a missing Zenz
runtime; a failed Zenz scorer at rest keeps `scorer_rest.log`. The newest 20
such runs are kept, within 1 GB; older ones are removed. Its tests:
`python3 tools/titiq_verify/keep_failures_test.py`.

Look at the PNGs as well as the result line.

## Run every local check

`tools/check.zsh` includes the [full run](#run-it). When splitting it for
safety, use `tools/check.zsh --no-verify` for the other stages.

Its verify stage runs `verify.zsh`, as the
[PR checklist](#pull-request-checklist) does.

It checks [Swift input boundaries](#swift-input-tests) and the launch
boundary (`tools/check_launch.zsh`, below), checks [state ownership](#swift-and-session-state-ownership), runs SwiftLint
`--strict` and buildifier, and tests how Bazel targets are selected and
how the XCTest and Session runners report results. It then runs the Bazel tests
the change can affect (`-c opt --config=oss_macos`), the local
[conversion comparison and C++ analysis](titiq_evaluation.md#pull-request-checks)
(requires committed sources, the model and pinned tools), the tests
that open windows in a VM (`window tests (VM)`), `verify.zsh`, and
`vm-e2e`. Tests tagged `also_fastbuild` check parts that only the developer
build has (the debug settings), so they run once more without `-c opt`, in
their own output base. Bazel test selection uses changes under `src/` since
`git merge-base HEAD main` plus uncommitted and untracked files. It also
checks files directly referenced by tracked symbolic links under `src/`.
For changes to the Swift state table, see [Swift input tests](#swift-input-tests).
The script ends with one PASS, FAIL or SKIP line per stage.
Exit 0 means the selected stages reported no failures. Inspect SKIP and
REVIEW separately. An ordinary stage failure returns 1, including a failed
[conversion comparison](titiq_evaluation.md#reading-exit-statuses).
An unknown `tools/check.zsh` option returns 2 before any stage runs.
With the #161 fix a window safety stop from `verify.zsh` skips `vm-e2e`
and returns 4.

The tests that open windows (tag `shows_windows`: the settings window's
tests) do not run on this Mac: their windows would come up in front of the
person working, and keys typed meanwhile could reach them. `window tests
(VM)` builds them here and runs them in a throwaway macOS VM with
`tools/titiq_vm/xctests.zsh` (see [titiq_vm.md](titiq_vm.md)); the VM takes
about 1 to 2 minutes on top of the tests. Without a VM (the same cases as
`vm-e2e` below, or `--no-vm`) they are skipped, with the reason on the
stage's line, and not run here. `bazel test` on its own still runs them on
this Mac.

`vm-e2e` runs `tools/titiq_vm/e2e_textedit.zsh`. It builds its own
package, installs it in a throwaway macOS VM, and types `nihon` and Return
into TextEdit there, expecting `日本` (see [titiq_vm.md](titiq_vm.md)). It
runs when anything under `src/` or `tools/titiq_vm/` changed, and takes
about 80 seconds plus the package build. It is skipped, with the reason on
its line, when Tart or the golden VM `titiq-golden` is missing, or when two
macOS VMs run already (the most macOS allows).

| Option | Effect |
| :-- | :-- |
| `--all` | Select all Bazel tests except those tagged `manual` or `nomac`, and request `vm-e2e` regardless of changes. |
| `--base=<ref>` | Compare with `<ref>` instead of `main`. |
| `--no-verify` | Skip `verify.zsh`. |
| `--no-vm` | Skip `vm-e2e` and the tests that open windows. |
| `--lint-only` | Run documentation, boundary and state checks, SwiftLint and buildifier. |
| `--lint-only=macos` | Run the six lint stages other than buildifier. |

On pull requests, GitHub Actions runs `--lint-only=macos` and buildifier
in parallel on macOS and Linux respectively. The state check follows the PR
head's first-parent history for `State-Review` trailers and compares against
the PR base SHA. The full local `tools/check.zsh` still runs all seven stages,
the tool regression suite, Bazel tests, C++ analysis and conversion quality
checks. A green lint workflow alone does not establish that these passed.

Locally, SwiftLint and buildifier come from Homebrew. The script warns when their
versions differ from SwiftLint 0.61.0 and buildifier 10.2.0.

SwiftLint runs strict with the default rules on every Swift file
(`tools/check_swiftlint.zsh`): any violation fails, and a `.swiftlint.yml` has
no effect. The only exceptions are the `swiftlint:` commands listed in
`tools/swiftlint_exceptions.txt`, each with its reason in the source: five
switches over a closed list that hand each kind on, where splitting the list
would remove no decision (#360), and the length of `InputState.swift` and `Core`, which
keep several private records in step (#386). A command that is not listed or
has moved, and a listed one that is gone, fail. An entry added to the list
passes, so review watches changes to the list and to the script. Solve a new violation by
responsibility; an exception needs the user's decision.
The length of `InputState.swift` has no automatic limit, so review watches what
is added to it. CI runs the same SwiftLint script. The [main branch rules](https://github.com/nissy/Titiq/rules/30088486)
require both lint jobs to pass before merging.

### Swift and Session state ownership

Run `tools/check_state.zsh origin/main` to check state
changes alone. Use the intended integration branch as the argument. Local
`check.zsh` passes its `--base` (default `main`). For the manual lint workflow,
set `state_base` to the remote integration branch to cover the whole PR; it
has no default. Both compare from the merge base and use the Swift parser in
Xcode. Run the fixtures with
`tools/check_state_test.zsh`.

[The checker](../tools/check_state.swift) parses Swift under `src/`, including
new files and conditional branches. An empty input or invalid syntax fails.
The checker loads SwiftSyntax from Xcode's toolchain (`lib/swift/host`).
An Xcode update that breaks module loading fails this stage.
The following changes fail even when the old version has the same problem.

- Declaring `Core.state` other than as `private let state: EditState`, or
  making it in `Core.init` with anything but a direct `EditState(...)`
  construction. A new EditState starts the revision again, and a shared one
  carries another Core's revision and Undo. As a constant of a final class,
  the compiler rejects any later replacement.
- Declaring Core's other records other than as `private let session =
  FieldSession()`, `private let candidates = CandidateDisplay()` and
  `private let reservations = CallbackReservation()` (#360), or holding
  another of these types under another name. A new session forgets the
  field held and the marks of fields left; each is the one of its kind.
- Renewing an operation's evidence other than at its ends
  ([the transition checks](../tools/check_state_transitions.swift), #360):
  `state.renewEvidence()` only in `Core.start`, `Core.finish` and
  `Core.revokePreview`; inside EditState only `retire` and `prepared` call
  `renewEvidence()`, and `renewEvidence` alone calls its slot's. Every
  reference counts, whatever its receiver or quoting: only a direct call on
  the one receiver each place names, in the own body of that function as a
  member of its type, never a function value, a closure, an accessor or a
  nested function. EditState declares `private let slot: EvidenceSlot`, made
  in its initializer, and `var evidence: EditEvidence { slot.current }`.
  Renewing it within an operation would forget that the field was seen
  protected (#257). The receiver is matched by name, so a local of the same
  name (`let slot = other.slot`) is left to review, as is any code added to
  EditEvidence.swift, which is the one place that can make an evidence.
- Entering recovery other than by its two transitions
  ([the recovery checks](../tools/check_state_transitions.swift)). Inside
  [EditState](../src/mac/swift_input/EditState.swift) only `enterRecovery` and
  `restoreInterrupted` write a newly built recovering mark into the stage
  (other transitions may put back a stage that is already recovering, as
  they found it); only `Core.enterRecovery` calls the first and only
  `Core.activate` the second, and EditState calls neither itself. Activation
  may restore a different field after it retires the previous presentation
  (#237, #360). A mark that `state.retire` or `state.wrote` returns enters
  recovery at once: the call is the only condition of
  `if let mark = ... { enterRecovery(mark) }`, with no other statement or
  else branch. Every write of the stage in EditState is an item to review.
  The stage itself has a private setter, so no other file writes it
  (compiler).
- Changing the three direct effects of `Core.enterRecovery` (#340). Entering
  recovery must retire candidate actions and cancel the reservation. Each
  statement must occur once, unconditionally. Keep the method small. This
  syntax check deliberately requires the current parameter name and spelling.
- The reservation itself is closed by its type
  ([CallbackReservation](../src/mac/swift_input/Reservation.swift), #360):
  Core holds it privately; other files of Core read the reservation and clear
  it, and only `Core.reserve` makes one, with its timer in the same step. Its
  state is private to its file, a notice is made only by `reserve`, and a
  notice is matched to its reservation and mark, and taken, in one transition
  (`receive`). No syntax rule covers it.
- Direct references inside Core to the named host types, timer, task, dispatch
  queue or secure-input API listed in the checker. Return an effect instead.
  This checks both the class and extensions, including mixed files.
- Adding a second production `Executor.run` (#316). Removing the only entry
  also fails.

[The learning check](../tools/check_learning.py) uses Clang raw tokens from
`src/session/session.cc` without building Mozc. It checks ownership of
`learning_outside_undo_`, transfer to punctuation and the explicit cleanup
around stack removal (#330). Direct stack operations of unknown shape fail.
In all product files that name a conversion request, it also refuses one made
without the context of the field (#483): a `ConversionRequestBuilder` outside
the list in the checker other than `From(request)`, a context set afterwards,
a `ConversionRequest` made without a builder, and an empty
`commands::Context` in `src/engine` or `src/session`, however it is made. Tests and evaluation tools are left out. Add to
the list only a lookup made on behalf of no field.
In `src/session/session.h` it requires every member of `Session` to be in
exactly one of the lists `kRetryRestored`, `kRetryRestoredInPart` and
`kRetryLeftAlone`: a member added without a decision would not come back at
the end of a round of the retry key (#541).
These narrow checks depend on the spelling and adjacency of operations. Review
a refactor with the fixtures and Session tests. They cannot establish runtime
ordering through aliases, macros, other files or all conditional paths.
Keep the Backspace, text Undo and protected-input tests. For Swift, keep
the interrupted correction and reactivation tests even when the lint passes.

#### Regression checks for previously missed transitions (#342)

The [Swift checks](../tools/check_state_proofs.swift) run in the same syntax
visitor. The learning checker checks three short Session method bodies and
requires both execution paths to call `FollowClientRevision`. Removing an
entire required boundary fails too.

| Earlier fix | What a change must preserve |
|---|---|
| #238 | Leaving demotes the shown list. Only a successful presentation of the requested ID may promote it. |
| #237, #316 | A correction's notice is refused in another field or under another operation's token; the record matches it to the current reservation and mark (CallbackReservation, `ReservationTests`). A firing timer needs the same owner and client. |
| #328 | Swift expires text Undo when it advances the revision, in one transition (`EditState.advance`, `UndoSafetyTests`). Session clears Undo when the client revision changes. |
| #415 | Where the last write left the caret goes with the same transition; expiring Undo alone keeps it (`Resting`, `CaretMovedTests`). |
| #327, #330 | Transfer the learning ID before clearing Undo. Release it for private input or disabled persistence. |

These rules intentionally cover the direct forms used by the previous fixes.
Writes the visitor does not see as writes to `Core.state` pass: through a
tuple, an alias of `self`, a key path, `swap`, an optional chain, a mutating
helper of another type, or a local declaration that shadows `expected` or
`answer`. [#370](https://github.com/nissy/Titiq/issues/370) closes them by type
instead, one state at a time; the candidate list, the reservation and the
context revision are closed (below); recovery is next. A rename or
equivalent rewrite can fail. Review the state transition and
update the checker and its negative examples together. Matching the guards
does not prove that a helper returns the right value or that all paths reach it.
Run the candidate, delayed callback, revision and learning tests as well.

#### State closed by its type (#370)

[CandidateDisplay](../src/mac/swift_input/Candidates.swift) is the one
record of the candidate list. Core holds one instance as a private constant,
and its state is private to its file: outside the file only its transitions
change it (stage, request, answer, leave and withdraw). A list is shown only
by `answer` with the receipt of the request awaited. Only the executor
makes a receipt (`CandidateReceipt`, whose initializer is private to
[Executor.swift](../src/mac/swift_input/Executor.swift)), in
`Executor.present`, from the bridge's acceptance of that very call. A
request (`CandidateRequest`) carries its operation, list and reply, and only
`request` makes one; the bridge is shown that request's own list, and
requests are told apart by identity (`CandidateRequestID`, which is all
that the call's record and its receipt keep, so a retired call holds no
text). So a receipt fits no other request, list or record, and leaving the
field or any other answer ends the wait.
The executor keeps no list of its own: a
renderer choice goes to `Core.candidateTarget`, and ending a hold revokes
the list before the timer stops (`Executor.leave`).
[The closed-state check](../tools/check_closed_state.zsh) compiles each file
in `tools/closed_state/` with the product's input sources as another file of
the module (stage "Closed state types"). The control, which uses the
transitions, must compile. Each other file is one way around the type and
must fail, every error matching one of its `// expect:` lines and every such
line matched, so a failure for another reason (a missing dependency, a typo)
does not pass.

The same stage fails when the input's own sources compile with a warning, and
the tests of the input are built with warnings as errors (#360). The product's
build does not fail on one, since a new SDK may add some. Neither covers
`Trace.swift` or what is under `#if TITIQ_SWIFT_TRACE` or
`#if TITIQ_VERIFY_INSTANCE`; `TraceWords.swift` is covered by its test.

| Way around the type | What stops it |
|---|---|
| Direct write, tuple assignment, alias, key path, `swap` of the state, optional chain | The state is private to its file (compiler) |
| Helper of the type in another file | Private state (compiler) |
| Building a shown list outside the answer | The cases are private (compiler) |
| Swapping, moving or replacing the record, or keeping an earlier one and putting it back | Core holds it as a constant (compiler) |
| Reaching Core's record from another file | It is private to Core (compiler) |
| Making a receipt anywhere but the executor's answer, by its initializer or one of an extension | The initializer is private to Executor.swift, and a class's extension can only hand its initializer to the file-private one (compiler) |
| Showing a list without a receipt, however the call is spelled | `answer` takes the receipt (compiler) |
| A subclass that replaces `answer` | The class is final (compiler) |
| Making a request by hand, for a list or operation of one's choosing, by its initializer or one of an extension | Only `CandidateDisplay.request` makes one; a class's extension can only hand its initializer to the file-private one (compiler) |
| Making a server result (`Core.ServerResponse`) outside InputState.swift, by its initializer or one of an extension | The initializer is private to InputState.swift, and a class's extension can only hand its initializer to the file-private one (compiler). It is made only by `Core.Reduction.respond`, which `Core.Reduction.replied` ([Completion.swift](../src/mac/swift_input/Completion.swift)) calls once `Core.complete` has matched the started request and ended its stage. That nothing else calls `respond` is review |
| Changing the edit's stage, making or starting a request (`Exchange`), or planning a write (`PlannedWrite`) other than by EditState's transitions | The stage's setter, both initializers and `Exchange.start` are private to EditState.swift (the stage's cases are in [EditStage.swift](../src/mac/swift_input/EditStage.swift)), and both are final classes (compiler). The transitions that begin an operation check the ready stage, a request or a write first; those that end an awaited answer (`prepared`, `answered`, `wrote`) change nothing unless the stage is still the named operation's or write's. `prepared` and `answered` tell Core when it is not; `wrote` returns nil both then and when it ends normally, and relies on `Core.complete` matching the write first. `retire`, `requireProof`, the field's own changes (`awaitReset`, `leaveField`, `restoreInterrupted`) and `enterRecovery` run unconditionally; the state lint checks the callers of `enterRecovery` and `restoreInterrupted` and what Core does with a mark `retire` or `wrote` returns, and review the rest |
| Making a write receipt (`Core.AppliedCommit`) no write callback gave, or a permit (`Permit`) Core never issued, by an initializer of an extension | `AppliedCommit`'s fields are private to its file, and so is the `returned` field a permit needs (compiler) |
| Putting a reservation in place, or making a due notice, without `CallbackReservation.reserve`; reaching Core's record from another file; replacing its matching by a subclass | Its state is private to Reservation.swift, Core's record is private to InputState.swift, the notice's initializer is private to Reservation.swift, and both are final classes (compiler) |
| Delivering a notice under another operation, or a notice of an earlier or another record (a record of one's own can make a notice of any token and number, as the tests' `strayDueNotice` does) | Not a compile error: Core matches the notice's operation and the record matches the notice by identity and its mark (`ReservationTests`) |
| Putting a saved evidence back, or making one outside its slot | `EditEvidence`'s initializer is private to [EditEvidence.swift](../src/mac/swift_input/EditEvidence.swift), whose `EvidenceSlot` only ever replaces it with a new one; `EvidenceSlot.current`'s setter and `EditState.slot` are private, `EditState.evidence` and `Core.facts` only read, and both classes are final (compiler). The declarations of `slot` and `evidence`, and where and on what it is renewed, are the state lint's (above); code added inside EditEvidence.swift is left to review |
| Changing the field's hold, its capabilities or a left field's mark outside [FieldSession](../src/mac/swift_input/FieldSession.swift)'s transitions, or replacing its type by a subclass | The hold and capabilities have private setters, the marks are private, and the class is final (compiler). Core holds the one session as a private constant (compiler from other files; the state lint checks the declaration, as it does for `state`, `candidates` and `reservations`) |
| Advancing the context revision outside EditState, or replacing Core's EditState (a new, saved or other one) | The revision's setter is private to EditState, EditState is a final class, and Core holds it as a private constant (compiler; the state lint checks the declaration) |
| Advancing the revision without expiring Undo or a Kana press inside EditState | Not a compile error: `advance` does both in one transition (`UndoSafetyTests`) |
| Making a request's identity by hand, to stand for another request | Only a request makes its `CandidateRequestID` (compiler) |
| Answering a request with the receipt of another, of an earlier request or of another record | Not a compile error: `answer` matches the awaited request by identity (`CandidateDisplayTests.anotherRequestsReceiptShowsNothing`) |
| Presenting a request the record does not await (one of another record, or one made inside `send`), so the bridge shows one list while the record awaits another | Not a compile error: the bridge may draw it, but its answer does not answer the awaited call, so Core authorizes neither list for candidate actions (completion match and `answer`) |
| Presenting a request for another operation | Not a compile error: `Executor.present` refuses a list whose request belongs to another operation |
| Code in Candidates.swift itself, a receipt made in Executor.swift other than by `Executor.present` after the host accepted the list, or a call of `answer` that drops a receipt it has | Not closed: the candidate tests |
| Raw memory or an unsafe cast (`unsafeBitCast`, `Unsafe…` pointers, `withMemoryRebound` and the like) to make any of these | The usual names are refused in the Swift input sources ([the input boundary check](../tools/check_input.swift) lists them); a forgery made on purpose some other way is not closed and is left to review |

Each warning the merge base does not have needs a review record before the
change can pass (#363, [the record check](../tools/check_state_reviews.swift)).
A finding matches one at the merge base with the same
rule, file, function and syntax, whatever the order of lines; a changed or
added line is a finding of its own. A warning ends with `[review <id>]`. The
id covers the rule, the file and function, and the syntax the finding rests
on: the declaration, the assignment, what receives an `inout` field (the
nearest call, macro or subscript, else the statement), the captured
assignment, or the function. Changing that syntax gives a new id, so an old
record does not cover it. Record each in the commit message as a Git
trailer, spelled exactly so:

```text
State-Review: 1dfe538b0d6d keep: the hold ends with the key; endHold is its one exit
```

Only the newest commit since the merge base, along the first parent, with any
`State-Review` trailer counts, and it must name every warning, each once, with
the reason it stays. A finding fixed in a later commit leaves its old record
behind: commit a new set, with `State-Review: none` when nothing is left. A
warning without a record, a record without a warning, a malformed record, or
findings in the work tree that differ from those at HEAD fails. So commit
first, run the check to see the ids, then add the trailers with
`git commit --amend` or a new commit.

The place of a finding is the file, the type and the name of the nearest
`func`. Bodies that are not a `func` (initializers, deinitializers, subscripts,
every accessor, closures in a type) count as the type alone. So moving a line
between overloads, between such bodies, or into a closure or a condition in
the same function keeps its id. An `inout` write rests on what receives the
field, so changing what is around that call keeps its id too. Neither does the
id see a change in meaning that leaves the syntax the same, such as negating
the condition around it. Copy the same reasons into the PR. Local `check.zsh`
and the macOS lint job enforce this.

| Warning | What to review |
|---|---|
| `stored-state`, `shared-state` | A new stored `var` in production, including one with observers. A var counts by where it is declared: a type member (also under `#if`, also in a type nested in a function) or a var at the top of a file. A local of a function, init, getter (implicit or spelled), setter or closure is not state (#363). Who owns it, when does it expire, and can an existing value supply it (#314)? |
| `state-write` | More assignments or `inout` arguments involving `Core.state` or its members in a given file and function. Can an existing transition handle the operation? |
| `possible-cycle` | A closure on the right of `object.member = …` refers to that object, possibly inside another closure. Check whether the object retains it and whether it is released on rejection as well as success. |
| `duplicate-body` | Each copy of a whole function body with at least three statements and 50 tokens, found more than once. A copy in a place or of a function that the base does not have is new. Compare both locations before sharing logic. |

The last two checks include test code. The parser compares syntax, without
type or lifetime information. Renames can produce warnings. Aliases, indirect
writes, implicit captures, reference cycles through other objects, and equivalent
logic with different tokens can escape detection. These checks cannot prove
that cleanup runs on every path. Keep the interrupted operation and normal
control in the tests. See [the design principles](titiq_design_principles.md).

### Swift input tests

Run [`tools/check_input.zsh`](../tools/check_input.zsh) from the repository
root to check the Swift input boundary alone. It uses SwiftParser from
the active Xcode toolchain and Clang tokens to check document access,
the write permit and calls to Mozc in `src/mac/swift_input/` (excluding
test doubles). This checks source locations and signatures. It cannot
prove that a write actually took effect or that a callback still belongs
to the same field. Cover those cases in regression tests.

The [Swift state table](titiq_swift_input.md) is also
[test input](../src/mac/swift_input/BUILD.bazel)（`generate_matrix_test`）.
Changing only the linked document selects `generate_matrix_test` and `input_contract_test`
([#227](https://github.com/nissy/Titiq/issues/227)). The optimized test run
enables `swift.enable_testing` for `@testable import` when it includes
`input_contract_test`. This option does not change package builds.
To run both configurations manually, use these commands from `src/`.

```sh
bazelisk test --config=oss_macos -c fastbuild \
  //mac/swift_input:generate_matrix_test //mac/swift_input:input_contract_test
bazelisk test --config=oss_macos -c opt \
  --features=swift.enable_testing //mac/swift_input:input_contract_test
```

### TextEdit stress comparison

`tools/check.zsh` runs the ordinary tests first. Every test run, including
`--tests-only` with no affected targets, also runs
`//mac/swift_input:textedit_stress_test` explicitly. Lint alone does not run
tests. The manual target retains the original assertions and can fail when
invoked directly. Its raw results are in its Bazel `test.log`.

The comparison requires the target to run once. It checks the two
[TextEdit counterexamples](titiq_swift_port.md#textedit-の実測と耐性試験2026-12-21)
against the [10 diagnostics](../tools/textedit_stress_expected.txt) recorded
at `a76861e7a`. The tests also check the document, mark, selection and
writes so that a different outcome cannot hide behind the same count.
`KNOWN` identifies an unchanged failure. `FIXED` means the whole case
passed this time. A passing comparison does not count a known failure as
an ordinary pass. Missing, repeated or unexpected results fail the check.
Investigate any diagnostic change before updating the reference. Move a
confirmed fix into the ordinary suite so a recurrence blocks integration.

For changes to marked text, `MarkLookTests` in `input_contract_test` compares
the mark Swift builds and the bridge writes with the system's IMK attributes.
Other Swift tests use simulated input fields. To check the Swift controller in
TextEdit, [pass the selected package to the VM](titiq_vm.md#run-the-check).

## The two checkers

For key handling, find the corresponding tests in the
[input state and key table](titiq_input.md).

**Session scenarios** (`scenarios/session.json`) run through
`//session:session_handler_main`. They cover conversion logic: the
composition, the corrections the session reports, the focused and listed
candidates, and the committed text. They take about one second in all.

On macOS the ordinary test-only `session_handler_main` starts with a fresh
profile and log directory before parsing flags, also in interactive mode.
Explicit `--profile` and `--log_dir` should point only to disposable data.
Neither option selects the scorer. Both the server directory and the socket
are under the private temporary root, so the installed scorer cannot inherit
the test runner's pipes or receive requests. Failure to create the root stops
the command. The separate verification build below keeps its own names and
staged scorer.

Session and the typing correction measurement read the same `SHOW_OUTPUT` format,
including older binaries used for comparisons. They restore quoted text and
escaped UTF-8 bytes before comparing. A missing composition is empty. An
unreadable value, incomplete output or inconsistent segment length fails the
run. Session records the cause in `result.json` and `result.log`, and both
tools keep the raw output in `output.txt` on a failure.

For #548, run the five `chrome548_` cases in
`tools/titiq_verify/scenarios/editor_chrome435.json` with the staged model.
`change_page` replaces the page text while preserving the reported selection
and mark. A host configured with `text` also keeps its text copy.
`correction_scheduled` checks both the engine and the timer. After a real
pause, `page_untouched` checks that the stale mark survived without either
write method, the real mark has ended, and there was no correction poll in
the scenario. The field case models a new destination behind the same client.
Use `TITIQ_VERIFY_ZENZ_DELAY_MSEC=100` to put the change before the old
timer when comparing revisions.

**LiveEditor scenarios** (`scenarios/editor.json`) run in `//mac:live_editor_qa`.
The [LiveEditor target](../src/mac/BUILD.bazel)（`live_editor_qa_lib`） links the same Swift
input controller as the product. For example,

```sh
tools/titiq_verify/verify.zsh --editor-only --only=save_after_next_key
tools/titiq_verify/verify.zsh --editor-only --no-build --jobs=4
```

The runner checks the input controller of its private copy before starting any
scenario, so that `--no-build` never uses an executable from before
[#226](https://github.com/nissy/Titiq/issues/226) with another input. The
summary and each scenario's `input_controller` record it. The
runs also compare `swift_keys` counted inside InputDriver with `keys_sent`.
The PR checker compares both counts with the scenario plan. Each character
in `type` and each `key` sends one event, including repetitions from `repeat`
and nested `times` steps. A scenario without keystrokes may report zero.

The Swift controller receives a local field in place of the IMK server. It
uses the normal driver, session commands and rendering code with a local
session and renderer. The editor's input source, keyboard layout and window
are independent of the frontmost app. Saving tests write the editor's text to
a temporary UTF-8 file and read it back. Use the [test mapping](titiq_swift_port.md)
and [real apps](titiq_swift_design.md#基本の仕上げから配布切替まで) for OS callbacks,
app-specific document access and saving, and actual window ordering.

For learning across restarts, use [matching test profiles](titiq_quality.md#確定した本文と次回の候補を比べる)
and compare [the committed range and learning decisions](titiq_architecture.md#同じ表記の学習方針だけを変える).

LiveEditor runs the controller, engine and candidate and ruby renderer
in one process. Keys are posted to that
process only, so:

- no input source is switched;
- no permission prompt appears;
- the installed IME is not involved;
- no tool, browser or other app is opened.

Everything the IME opens through Launch Services, a tool, the error dialog
or a link, goes through one launcher in `base/mac/mac_process.mm` (#282).
The converter and renderer started through launchd are not part of it. A
process opens nothing until its entry point enables launching: only the IME
(`mac/main.mm`), the settings app (`MKInitialize`) and the tool apps
(`MKStartTool`, for the error dialog) do. Tests and the LiveEditor never do,
so a request there is refused and counted, and opens nothing even when a test
forgot its fake. The log keeps only the application's file name or the URL's
scheme. In the LiveEditor a refused request is a safety stop, like a shown
window: it is never retried and ends the run.
Tests check what would open with `FakeMacLauncher`
(`base/mac/mac_process_testing.h`); none swizzles NSWorkspace.
`tools/check_launch.zsh` fails `check.zsh` when code in the IME, the settings
app, the LiveEditor or their tests calls an NSWorkspace or Launch Services
opening API anywhere but that launcher, and when any file but those entry
points names `EnableMacLaunching`, `MKInitialize`, `MKStartTool` or the Swift
wrappers that call them. It looks for the NSWorkspace and Launch Services
opening APIs by name; a selector built from a string, `NSTask` running `open`,
or a SwiftUI text link is not caught. What the tool apps (`gui/mac_tools`) open
themselves is outside it; the uninstaller opens nothing and is checked.

The run keeps out of your way while you work on the Mac:

- The input controller and renderer use AppKit views and lay them out to
  the right of all displays. The checker records window stacking and
  visibility in memory. No window is ordered onto the desktop, even
  briefly, and the Mac's screen arrangement stays unchanged.
- The checker independently inspects the real window list and screen
  positions, including any window that bypasses recorded ordering. If a
  window appears, takes the keyboard or activates the app, the checker
  hides its windows and fails the run. Running siblings stop and pending
  scenarios are skipped. The offending result keeps its FAIL, including
  when a known issue would otherwise match. Earlier failures awaiting a
  retry stay failed. The LiveEditor output folder keeps a `.safety-stop`
  marker. See [the limits of a batch stop](#run-it).

Screenshots draw the editor's own views into a bitmap in stacking order.
The editor is inactive, with a grey title and no insertion point. An
automatic run checks requested visibility, placement, contents and pixels.
To compare actual AppKit ordering, run the same binary and scenarios in a
disposable VM via `tools/titiq_vm/run.zsh` with `TITIQ_VERIFY_VM_WINDOWS=1`
in the guest script. The window safety checks also apply there. The first
lines of each `result.log` identify detached or AppKit (VM) ordering.

### Typing into the LiveEditor by hand

`tools/titiq_verify/verify.zsh --manual` builds the same editor and opens it
as an ordinary window that takes the keys you type, so a change can be tried
without installing anything. It starts in hiragana mode with live conversion
and Zenz on. `--manual=name=0,name=1` sets the names of a scenario's `config`
(for example `--manual=zenz=0`).
Close the window, press Cmd-Q, or press Ctrl-C in the terminal to finish.

The editor runs the Swift controller, engine, renderer and Zenz in one process,
with an empty temporary profile: nothing is learned between runs, the
installed IME is not involved, and no input source is registered or selected.
It differs from an installed IME in that it is always this one editor (other
apps answer an input method differently), and in that the 英数 and かな keys
also switch the Mac's own input source, as they always do. The keys and the
calls the editor received are written to `out/<time>/manual/result.log`.

Both checkers are built with `--define=TITIQ_VERIFY_INSTANCE=1`. On macOS this
moves every name they could share at run time with the installed IME: the
profile and log folders (`TitiqVerify`), the Zenz scorer socket
(`titiq-verify-zenz`, or `titiq-verify-zenz-<slot>` under `--jobs`, in the
user's own temporary folder; the converter talks only to the scorer that
live_editor_qa started, named by `TITIQ_VERIFY_ZENZ_SCORER`) and the dictionary cost socket
(`titiq-verify-cost-v1`). The installed IME's folder is never used to start
programs. Because every run of the checkers shares these sockets, only one
run of `verify.zsh` or `tools/titiq_eval/compare.zsh` uses them at a time:
a run that finds another one prints `waiting for another run
of the checkers to finish` and waits (`tools/titiq_verify/run_lock.zsh`, a
lock in the user's own temporary folder that goes away with the script, even
when it is stopped). While waiting it says every minute which run holds the
lock; `--manual` holds it until its window is closed. The slots of `--jobs`
are inside one run and are not affected. Two things the lock does not cover:
only `verify.zsh` builds before locking (`compare.zsh` locks before updating its shared worktrees), so a second verification in the same work tree can
replace the checkers the first one is running (run them from separate work
trees); and `session_handler_main`, `live_editor_qa` or `session_matrix.py`
called directly take no lock, so do not run them while another run of the
checkers is going. The define is for the checkers only: the IME's own entry point
refuses to build with it, so a shipped build cannot carry it. Each scenario runs in its own process with an empty temporary
profile under the run's output folder. Nothing needs to be installed.

For scenarios marked `"requires": ["zenz"]`, `verify.zsh` builds the Zenz
scorer and stages it into the run folder (`zenz_runtime/`) with the model from
`src/mac/installer/zenz_runtime` (see its README for staging it). The scorer
runs the model in its own process. The LiveEditor starts that scorer for the
scenario and stops it afterwards. The session checker
(`session_matrix.py --jobs=N --zenz_runtime=<dir>`) starts one scorer per slot
for the whole run, on the slot's own socket, and runs its scenarios through
them. If the model is not staged, those scenarios report `SKIP`. With a
runtime supplied, a missing executable, a slot already in use or a startup
timeout fails the check. LiveEditor reports the startup failure immediately
and keeps its `scorer.log`. It never retries startup on a different slot.
`zenz_settled` fails when Zenz never ran, for example when the scorer could
not be reached.

The automatic LiveEditor runner, its scenario processes and the checker
scorer watch their respective parents. A scorer normally releases its socket
and lock on shutdown. If it stalls for a second during shutdown it exits,
leaving the next lock owner to reclaim the socket. A full run tests parent
loss while idle and during a request, then reuses slot 8. This check uses a
temporary copy of the checker scorer without a model. The installed scorer
does not use this parent watch.

### Separating late replies from editor behaviour

The six `zenz_timing_*` cases in `editor.json` run without a model. The
checker supplies scores to the normal worker for a specific verification
target or holds its reply until cancellation. The session and input
controller retain their normal deadlines and callbacks. Each case checks the
exact decision, the marked text, the window layout and what Enter commits.

| Operation on かたがいたい | Immediate reply | No reply before the deadline |
| --- | --- | --- |
| Live on, finish typing | 肩が痛い | 方が痛い |
| Live off, press Space | 肩が痛い | 方が痛い |
| Live on or off, select 方が痛い, press Kana twice, then Space | 肩が痛い | 方が痛い |

In the reconversion cases, Kana twice leaves the original 方が痛い marked
without opening candidates or starting a correction check. Space starts
conversion and the check ([#154](https://github.com/nissy/Titiq/pull/154)).

The existing `requires` cases still test the real model. To compare it on
the host and a fresh VM, run these commands from the checkout root. Each
uses the same checker and staged runtime. Run them consecutively with a
new output directory for each measurement.

```sh
tools/titiq_verify/verify.zsh --session-only
bin="$(cd src && bazelisk info output_base)-verify/verify-bin"
tools/titiq_verify/zenz_timing.zsh --host "$bin" tools/titiq_vm/out/timing-host
tools/titiq_verify/zenz_timing.zsh --vm "$bin" tools/titiq_vm/out/timing-vm
```

The timing script exercises both Space and live typing without opening
windows. It starts with a fresh scorer per mode, repeats after the first
request, then runs two warmed scorers concurrently. Every attempt starts a
new profile. In `summary.txt`, `decode_ms` sums reported model work and
`elapsed_ms` measures the session from the first request through the final
decision, including any recheck. A dash indicates no measurement.
`timing` and `text` are separate. A timeout, missing response or wrong
displayed or committed text makes the script exit nonzero. Each attempt
keeps its trace and command output, even after a later success.

## Scenario format

A scenario file is a JSON list. Both checkers share the structure below.
Before moving a scenario, check the supported steps, settings and
[expectations](#checks). Session sees converter output. LiveEditor can
also check the document and the windows the input method draws.

```json
{
  "name": "typo_learning",
  "description": "What it shows, in one sentence.",
  "variants": {"suggest_off": {"suggest": false}, "suggest_on": {"suggest": true}},
  "config": {"live_conversion": true},
  "requires": ["zenz"],
  "width": 300,
  "known_issue": {"why": "...", "checks": ["first by itself: composition shows ありがとう"]},
  "steps": [
    {"type": "arigatpu"},
    {"key": "Space"},
    {"key": "Enter", "repeat": 2},
    {"times": 2, "steps": [ ... ]},
    {"config": {"suggest": true}},
    {"insert": "Text already in the document"},
    {"wait_zenz": 15},
    {"check": {"marked": "ありがとう", "mistyped": ["tぷ"]}, "label": "first by itself"},
    {"capture": "learned"}
  ]
}
```

These fields are optional:

- `variants` runs the same steps and checks once for each configuration,
  named `<name>.<variant>`.
- In LiveEditor, `width` sets the editor width for wrapping and `user_words`
  supplies temporary dictionary entries as `[reading, word]` pairs.
- `known_issue` applies to the LiveEditor only. `why` says why, and
  `checks` lists the failed expectations exactly as `result.json` reports
  them (`what`, with the step label first). Each must be exactly one of the
  scenario's own comparisons (#355): not a part of one, not one made twice
  (give the steps different labels), and not a window, key or launch check.
  A comparison made more than once, such as one inside `times` that runs
  twice or more, cannot be a known issue: the scenario fails instead, never
  hides it.
- `toggle_pin` (LiveEditor only) chooses the candidate list's menu item for
  the row showing that text, as the person would: it pins the candidate first
  for its reading, or unpins it. The command is the one the menu captures,
  and it reaches the input method through the renderer's receiver, as from
  the renderer process. The list must be shown and offer the item. Since
  this receiver is installed (#317), the Swift LiveEditor redraws a list it
  still shows as the product does, instead of issuing it again each time.
- In LiveEditor, `"zenz_response": {"target": "方が痛い", "prefer": "肩"}`
  scores the given leading alternative higher when checking that exact
  conversion. Other targets get agreement. Replace `"prefer": "肩"` with
  `"wait_for_cancel": true` to exercise the real deadline. Set `zenz` in
  `config` and omit `"requires": ["zenz"]` for a scripted response.
- `requires` (`["zenz"]`), `insert` and `wait_zenz` apply to both.
  `requires` lists known needs (only `zenz` so far), each once, in an array:
  a string such as `"zenz"`, `["Zenz"]` or an empty list is a mistake (#355).
  `repeat` and, in Session, `kana_twice` are whole numbers from 1 to 100,
  as `times` is, written without a point (`2`, not `2.0`). In the
  session checker, `insert` sets the text the application reports before the
  cursor (there is no document), and `wait_zenz` sends Zenz's callbacks after
  their delay, as the input controller does, until Zenz has answered.
- LiveEditor waits for the controller to handle the posted keys, then for
  a marker scheduled like the deferred candidate update (on the main
  queue). It does
  not wait for a timer due later, a Zenz reply or the panels' own delays
  (the info list): the next key comes before them, as in quick typing. A wait
  that runs out of time (4 s) fails the scenario and ends it, so that a key
  still on its way never reaches the later steps.
- `"until": "<text>"` on a LiveEditor `key` step presses the key until the
  composition is that text, `repeat` times at most, and fails if it never is.
- `"fast": true` on a `type` or `key` step (LiveEditor only) posts its keys
  without that wait, as when the next key is already on its way; `pause`
  then waits exactly that many seconds. Together they time a commit against
  what is still being worked out.
- LiveEditor's `wait` waits until nothing is pending (no session command on
  its timer and no Zenz check; the panels' own delays are not included),
  then moves the engine's clock on that many seconds without waiting, so
  that what the engine dates (learning, in whole seconds) sees the time
  pass. Pending work that outlasts the number plus 4 s fails the scenario.
  `wait_zenz` waits the same way, without moving the clock, and fails, ending
  the scenario, when a key or Zenz's answer is still pending after that many
  seconds.
- LiveEditor's `{"client_window_level": <number> | "none" | "throw"}` sets how
  the editor answers `windowLevel` from then on (by default it does not
  answer). The check `"panel_levels": <base>` expects every shown renderer
  panel at the levels for that candidate base: each shadow two below it, the
  bodies from one below to two above (#282).
- To type during a real Zenz check, LiveEditor's `{"hold_zenz": "<reading>"}`
  (with `requires` `["zenz"]`) holds the first successful real answer for
  that reading until the next `SEND_KEY` reaches the session, once.
  `{"wait_zenz_held": seconds}` then waits until the keys are handled and that
  check is held in progress, and fails the scenario if it never is. The
  session still gives a check up at its own limit (300 ms of real time,
  `kZenzLiveHoldMaxMsec`); a hold past it ends the scenario as a failure, not a
  pass. Do not use `pause` for this: the real check ends in milliseconds
  ([#293](https://github.com/nissy/Titiq/issues/293)).
- LiveEditor also supports `capture` to save an image and `select` to select
  the preceding UTF-16 units.
- In Session, `{"kana_twice": 1}` sends the script switch command once.
  In LiveEditor, send the actual `Kana` key twice to exercise the controller.

`type` accepts a–z, digits and `-,./;'[]\=`. `key` accepts these keys:

- Space, Enter, Backspace, Escape, Tab
- Left, Right, Up, Down
- `Shift+<key>`
- `Ctrl+Delete`, `Ctrl+Backspace` and `Ctrl+<letter>`
- LiveEditor also accepts `Kana`, `Eisu` and `Delete`.

Scripted Session and LiveEditor scenarios start with history and dictionary
suggestions enabled so the same candidate operations can be compared across
revisions. LiveEditor scripts also start with the reading panel enabled.
For the product's panel and suggestion defaults, use the top-level
`"panel_defaults": true` in LiveEditor (as in `reading_alone_off`). Manual
LiveEditor uses those product defaults. Explicit `config` values take precedence.

`config` names:

- `suggest` (automatic history and dictionary suggestions together)
- `history_suggest`, `dictionary_suggest` (control the two sources separately.
  Dictionary suggestions and manual predictions include conversions.)
- `reading_alone` (LiveEditor only, open the panel for the reading alone)
- `zenz`
- `live_conversion`
- `direct_commit` (commit on the configured punctuation marks)
- `spelling_correction`
- `learn_typing_corrections`
- `silent_client` (LiveEditor scenarios only): the editor answers as an app
  that tells an input method nothing about its text, neither its length nor
  what precedes the cursor. Many apps are like this; without it the editor
  always reports its text.
- `theme` (`auto`, `light` or `dark`), `size` (`small`, `standard` or `large`)
  and `font` (a family name): the input panel's three appearance settings;
  `number_keys` (`none`, `digits` or `letters`): the keys that pick a candidate
  (LiveEditor scenarios only)
- `dark`: the app's appearance, which the `auto` theme follows (LiveEditor
  scenarios only)
- `keymap`: a `session_keymap` name such as `KOTOERI` or `MACOS` (session
  scenarios only)

### Checks

Each Session scenario, after expanding variants and repeated steps, must
contain at least one Session check. An empty `check` object or a scenario
with only LiveEditor checks fails before the session starts. A missing
optional Zenz runtime can skip a valid scenario. An unknown check fails.

Each LiveEditor scenario must make at least one comparison of its own; the
window, key and launch checks every scenario gets do not count, and neither
does a check that compares nothing, such as `below` with nothing to place. A
scenario that compares nothing (no check, or an empty `check`) fails. So does
a step with a name the step does not read, such as a misspelled `chek`, a
scenario field that the checker does not read, such as a misspelled `require`
or a LiveEditor-only field in a Session scenario, `"times"`, `"repeat"` or
`"kana_twice"` that is not a whole number from 1 to 100 (its steps or keys
would never run, nor have their names read, or would not end), `"times"`
without a nonempty `steps`, a step (nested ones too) that is not an object, a value a check does not take (such as
`status_tag: true`), a `requires` that is not an
array of known needs, each once, a `known_issue` whose checks are not each
exactly one comparison the scenario made, an empty `variants` (the scenario would not run at all), an empty
`candidates_start`, and an unknown check. `comment` is the one name kept for
notes, and `description` for the scenario. Session refuses such scenarios the
same way, before it starts, except an empty `candidates_start`, which fails
when it is compared. Both checkers print line breaks in a value or a scenario name as `\n`,
so that each verdict stays on its own line for verify.zsh to count (#317).
These are mistakes in the scenario: `known_issue` cannot hide them, and they
end with status 2, so a parallel run does not retry them (#313). Session has
no process per scenario: it reports them as `FAIL`, with the mistake as the
reason, before the session starts. Either run then ends with 1, or 4 after a
safety stop. A `known_issue` check that was not reached, because the
scenario stopped early on a timeout or an exception, is not a mistake: the
scenario keeps that failure and its retry.

With a mixed check such as `{"check":{"marked":"あ","text":"あ"}}`, Session
compares `marked` and reports `text` as omitted in the summary and
`result.log`. In `result.json`, `checks` contains only the comparisons
performed. Each entry in `omitted` names the step label and the check.
Run the scenario in LiveEditor to verify the document text as well.
LiveEditor rejects checks it does not support.

| Check | Session | LiveEditor | Passes when |
| :-- | :-: | :-: | :-- |
| `marked` | ✓ | ✓ | The composition reads exactly this. |
| `marked_seen`, `never_marked` | | ✓ | The composition showed or never showed this spelling since the previous check. |
| `committed` | ✓ | | This text was committed by the step. |
| `saved_text` | | ✓ | The UTF-8 file read back from the scenario directory equals this text. |
| `text`, `text_suffix` | | ✓ | The whole document is, or ends with, this. |
| `correction` | ✓ | ✓ | Each entry is part of a reported correction `<typed reading>><corrected reading>:<type>`. `[]` means no correction. |
| `focused` | ✓ | ✓ | The focused candidate is this. |
| `focused_index` | ✓ | ✓ | The focused candidate index, counting from 0. With no focus, Session reports `null` and LiveEditor reports `-1`. |
| `candidate_at` | ✓ | | The listed page has the given rows at zero-based positions, for example `{"2":"トウキョウ"}`. |
| `candidates_start` | ✓ | ✓ | The candidate list starts with these rows. In the LiveEditor, the window must also be visible. |
| `candidate_count` | ✓ | | Number of rows on the displayed page, including zero when no candidates are shown. |
| `second_candidate` | ✓ | ✓ | The second row of the candidate list is this. In the LiveEditor, the window must also be visible. |
| `mistyped` | | ✓ | The ruby marks exactly these runs as mistyped, and the mark is visible: drawing them unmarked changes the ruby window's pixels. |
| `correction_window` | | ✓ | The line of the panel that names the correction (in vertical writing, the window below the composition) shows exactly this text (`null`: none). |
| `list` | | ✓ | `true`: a list (suggestions, or candidates being chosen) is on screen. `false`: none. |
| `status_tag` | | ✓ | `false` only: no state tag is on screen (the input panel no longer has one). |
| `ruby` | | ✓ | `null` means no ruby window is shown; a string means the ruby window shows exactly that text. |
| `reading_focus` | | ✓ | The highlighted part of the visible reading is exactly this text. |
| `reading_cut` | | ✓ | `true`: the reading has "…" and the window is half as wide as the display. `false`: the whole reading is in a narrower window (#416). |
| `reading_dividers` | | ✓ | The reading has a vertical bar at each segment boundary. An empty string means there are no dividers. |
| `wrapped` | | ✓ | The composition spans more than one line (`true`) or one line (`false`). |
| `layout` | | ✓ | Every window is on screen, nothing covers the composition, and the ruby sits beside the first or last line. |
| `below` | | ✓ | While composing, any visible panels sit below the last line. |
| `reading` | ✓ | | The reading being composed (the segments' keys) is exactly this. |
| `zenz_reason` | | ✓ | The check has finished with exactly this reason, such as `zenz_verify_space_timeout`. |
| `panel_levels` | | ✓ | Every shown renderer panel and shadow is at the levels for this candidate base (`renderer/mac/mac_window_levels.h`). |
| `zenz_held_until_key` | | ✓ | The answer held by `hold_zenz` was released by a key that arrived while the session still showed the check pending, not by a cancel, a stop or a key after the session gave the check up. |
| `zenz_settled` | ✓ | ✓ | No check is pending. `true` requires a known decision after a reply. `false` expects no confirmed answer, including skips, cancellation and timeouts. |

In LiveEditor, `known_issue` lists checks that are known to fail today. The scenario reports
`KNOWN` instead of `FAIL`. Once those checks pass, it reports `FIXED` and the
entry can be removed.

## Keeping the checks up to date

The scenarios describe behaviour: which kana count as mistyped, which word
comes first, what is committed. They change only when the behaviour changes,
and then in the same commit.

Everything that depends on the drawing is in the `look` block at the top of
`src/mac/live_editor_qa.mm`: renderer class names, the minimum pixel change
for a visible mark, and how close the ruby must be to the composition.

Example: if the strikethrough becomes a coloured underline, no scenario
changes. `mistyped` still reads the marked runs from `BuildLiveReading`, and
the pixel check still sees that the marked runs look different. If the ruby
window class were renamed, only `look::kRubyView` changes.

When the behaviour itself changes, the failure output names the scenario, the
step label, the expectation and what was seen. Update that expectation by
hand after checking that the new result is right. Nothing rewrites
expectations automatically.

## What is in the repository and what is not

In the repository:

- `src/mac/live_editor_qa.mm` and its targets in `src/mac/BUILD.bazel`
  (`//mac:live_editor_qa`, tagged `manual`)
- the `TITIQ_VERIFY_INSTANCE` define (`src/BUILD.bazel`) and the names it
  moves (`src/base/const.h`, `src/base/mac/mac_util.mm`,
  `src/base/system_util.cc`, `src/zenz/zenz_unix_socket_path.cc`,
  `src/ipc/macos_dictionary_cost_socket.cc`)
- the `//mac:__pkg__` visibility entries in `src/session/BUILD.bazel`,
  `src/renderer/BUILD.bazel` and `src/zenz/BUILD.bazel` that it needs
- `tools/titiq_verify/verify.zsh`, `tools/titiq_verify/session_matrix.py`,
  `tools/titiq_verify/keep_failures.py` and their Python tests
- `tools/titiq_verify/scenarios/session.json`,
  `tools/titiq_verify/scenarios/editor.json`: the standing scenarios and
  their expectations
- this document, and `tools/titiq_verify/.gitignore`

Not in the repository (ignored by `tools/titiq_verify/.gitignore`):

- `tools/titiq_verify/out/`: run results, screenshots, logs, the temporary
  profiles and the staged Zenz runtime
- `tools/titiq_verify/local/`: throwaway scenarios for a one-off check; run
  them with `--editor=` or `--session=`

### Isolated scorer thread comparison (#141)

Use the same optimized checker build for both binaries, a staged locked
model and a new output directory. Run one comparison at a time. Example:

```sh
tools/titiq_verify/zenz_timing.zsh --threads "$bin" tools/titiq_verify/out/screen1 40 screen gpu:444 gpu:244 gpu:244 gpu:444
```

Each argument selects CPU or Metal, followed by three digits for one new
token, multiple new tokens and the maximum number of scoring partitions.
These are limits, not measurements of simultaneous CPU execution. Only the
checker accepts TITIQ_ZENZ_VERIFY_CPU_THREADS and TITIQ_ZENZ_VERIFY_METAL_THREADS.
The old single digit TITIQ_ZENZ_VERIFY_THREADS sets both (scoring capped
at four). Mixing forms is an error. The harness clears inherited overrides.

Compare 664 with 444, 884, 144, 244, 424, 464, 484, 441 and 442 separately per device,
then reverse order. Use confirm for other readings. Cycle zero is excluded.
Each synthetic case measures a different reading, one appended token and
a full cache hit separately. samples.jsonl contains microseconds for Extend
(including synchronized logits and scoring), not screen latency. cpu-rss.txt
contains cumulative scorer CPU time and RSS in KiB at each boundary.
Separate live and Space traces include rechecks and failures. Inspect
timeouts, missing answers and the preedit and result files before drawing
conclusions. Never pool a fallback with an uninterrupted run.

The Metal default is 444 and the CPU default is 664. On arm64 the CPU
path also repacks eligible weights in memory at load, including after a
Metal failure. The model file is unchanged. Setting cpu:444 keeps repacking
enabled. Use a separate baseline build to measure the combined change.
Report startup cost and steady memory separately from growth over time.
Measure first and stable display, commit, flicker and repeated typing.
Separate unchanged successful displays from missing responses. For a fixed
set of N expected visible changes use ascending rank ceil(.95*N) with
unanswered events last. An unavailable rank, missing observation, regression
in text, candidate order, protection, learning or undo, sustained memory growth
or failure to reproduce an improvement blocks a default change.
