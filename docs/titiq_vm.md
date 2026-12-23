# Installing and typing in a throwaway macOS VM

`tools/titiq_vm/` installs the package in a throwaway macOS virtual machine
and types into a real app there. The Mac that runs it gets no IME, no input
source and no settings changes. It is meant for automated checks, by a person
or by an AI agent. It does not replace the final hands-on check on a real Mac
(see [titiq_verification.md](titiq_verification.md)).

Each run clones a prepared "golden" VM, starts it without a window, runs a
script in it over SSH, copies the results out, then stops and deletes the
clone. The clone is deleted also when the run fails or is interrupted.

## What you need

- An Apple silicon Mac with about 80 GB free. Tart keeps the downloaded image
  in its cache (35 GB), and the local copy and the golden VM are about 35 GB
  each (APFS clones share what has not changed).
- [Tart](https://tart.run/quick-start/) 2.42 or later, licensed under
  FSL-1.1-ALv2. Homebrew asks to trust the formula and its dependency
  `softnet`; trust only these two:

  ```sh
  brew trust --formula openai/tools/tart
  brew trust --formula openai/tools/softnet
  brew install openai/tools/tart
  ```

- The Cirrus Labs vanilla macOS image (about 30 GB to download), built from
  [vanilla-golden-gate.pkr.hcl](https://github.com/cirruslabs/macos-image-templates/blob/main/templates/vanilla-golden-gate.pkr.hcl):
  automatic login, SSH and screen sharing on, the user `admin` with the
  password `admin`, sudo without a password, Gatekeeper off, SIP on.

  ```sh
  tart clone ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest titiq-vanilla
  ```

- Xcode's `swiftc` (for `tis_tool`, a small input source tool) and the Bazel
  setup of the README, to build the package.

## Make the golden VM

The golden VM is made in three steps, because some permissions can only be
given by a person.

```sh
tools/titiq_vm/make_golden.zsh prepare   # automatic, about 30 s
tools/titiq_vm/make_golden.zsh grant     # opens the VM in a window
# ... give the permissions by hand, see below ...
tools/titiq_vm/make_golden.zsh finish    # checks them, saves titiq-golden
```

`make_golden.zsh discard` deletes an unfinished VM. `prepare --force` starts
again when `titiq-golden` exists; `finish` then replaces it. Titiq is not
installed in the golden VM.

`prepare` clones `titiq-vanilla` to `titiq-golden-build` (4 CPUs, 8 GB) and:

- puts the key `~/.ssh/titiq_vm_ed25519` (made if missing; no other key is
  used) into the VM, using the password once through `expect`, then turns
  SSH password login off;
- turns Gatekeeper back on (`spctl --status`: `assessments enabled`).

### Permissions given by hand

To type into apps and take screenshots, scripts run over SSH need macOS
privacy (TCC) permissions. For TCC, everything run over SSH is done by the
responsible process `/usr/libexec/sshd-keygen-wrapper`. macOS keeps these
permissions in databases that SIP protects: even `sudo sqlite3` cannot write
them while SIP is on (the way Cirrus Labs' base image grants them needs SIP
off). SIP stays on, so a person gives them once, in the VM's window:

1. Automation: if a dialog asks whether "sshd-keygen-wrapper" may control
   "System Events", click Allow.
2. System Settings > Privacy & Security > Accessibility: turn on
   "sshd-keygen-wrapper".
3. System Settings > Privacy & Security > Screen & System Audio Recording:
   turn on "sshd-keygen-wrapper". If it is not listed, click +, press
   Cmd+Shift+G, type `/usr/libexec/sshd-keygen-wrapper` and add it.

`grant` makes the requests so that the dialog appears and prints these
steps. `finish` reads the system TCC database (read only) for Accessibility
and Screen Recording, and checks all three by using them
(`guest/tcc_check.zsh`); the user's TCC database, which holds Automation, is
not readable over SSH on macOS 27. The permissions stay in every clone.

**Making the golden VM again after a macOS update (a new vanilla image)
needs these steps by hand again.**

The current golden VM was also set to Japanese by hand (`AppleLanguages`
`ja-JP`, `AppleLocale` `ja_JP`); the scripts do not do this. The check below
looks for the Japanese text of a macOS dialog, so it needs this setting.
When you make the golden VM again, do this too, in the VM's window after
`grant`, before `finish`: open Terminal in the VM, run

```sh
defaults write -g AppleLanguages -array ja-JP en-JP
defaults write -g AppleLocale ja_JP
```

and restart the VM from the Apple menu (Restart). The permissions above
stay. Then run `finish`.

## Run the check

```sh
tools/titiq_vm/e2e_textedit.zsh          # or --pkg=<Titiq.pkg>
```

Without `--pkg`, the script builds its own arm64 package in the default
Bazel output base with `-vm` appended. This also applies to `tools/check.zsh`.
The [default controller](../src/mac/BUILD.bazel) (`swift_input_enabled`) is Objective-C++.
For a Swift run, pass the exact [Swift build](build_mozc_in_osx.md#build-installer) with
`--pkg=/path/to/Titiq.pkg`. Record the commit, build flags and package
SHA-256 with the result. A previous build in `src/bazel-bin` has no effect
unless you pass it explicitly.

In a throwaway VM, `guest/e2e_textedit.zsh` then:

1. installs it with `sudo installer` and runs the packaged postinstall once
   more as root, as the Installer app runs it (for a command-line install it
   does not register the input source). The postinstall
   loads the converter and renderer LaunchAgents into the running session,
   registers the input source and starts `Titiq.app`. It ends with one line
   on standard output that records each step with a fixed word (#277); the
   VM keeps it in `postinstall.log`, and an installation by Installer writes
   it to `/var/log/install.log`. A converter or renderer that does not load
   is also reported on standard error ("could not load …"):
   `Titiq postinstall: session=… converter=… renderer=… registration=(…)
   start=…`. `registration` holds the exit status and the line of
   `Titiq --register_input_source` (`register`, `id`, `listed`, `state`,
   `selectable`, `enable`, `select`; see `src/mac/input_source_registration.h`),
   `command-line` when it did not run, or `output=invalid` when its output is
   not one line with these fields in this order. A failed step does not fail
   the installation. Which words a new install and an upgrade write on a real
   macOS is still to be read from a VM run;
2. answers macOS's confirmation "“Titiq”が“Titiq”を有効にすることを
   許可しますか?" (a sheet of System Settings) with 許可. The script clicks
   only when the sheet's question is exactly this one and its buttons are
   許可しない and 許可. Any other sheet fails the run. The script
   does this only in the throwaway VM, never in the golden VM or on the Mac
   that runs it;
3. opens a plain-text file in TextEdit, selects Hiragana (Titiq) with
   `tis_tool`, switches to Finder and back (an app takes up an input source
   selected this way only when it is activated again), types `nihon` and
   Return through System Events, saves with Cmd+S and checks that the file
   holds `日本`. This checks Return with live conversion on. It does not
   send Space. See [candidate keys by state](titiq_input.md#candidate-keys-by-state)
   for candidate navigation;
4. installs the package again while TextEdit stays open (an upgrade), types
   into a new document the same way and checks that a new `Titiq` process
   answered.

A first installation ends with a required logout (#221), so `run.zsh`
restarts the VM between steps 2 and 3; step 4 runs without a new login
session. The check also reads from the installer's own message that the
first installation asks for a logout and the upgrade does not. The split
check and the scenes still type right after the installation, without the
logout.

### Shared fresh-install checks

Both built-in TextEdit checks use the same fresh-install functions.
`run.zsh` sends their helpers automatically. The split check loads
`guest/textedit_setup.zsh` directly. Keep the upgrade and coexistence
checks outside the shared procedure.

The guest waits for the foreground System Settings window and then, after
installation, for the confirmation sheet (up to about 50 seconds per
observation loop, subject to system call delays). The sheet must hold
exactly two static texts: the question and Apple's notice
「入力ソースのデベロッパは、この入力ソースを使用して入力されたすべての内容にアクセスできるようになります。…」
(the Japanese string in `Localizable.loctable` of
`/System/Library/ExtensionKit/Extensions/KeyboardSettings.appex` on
macOS 27). Both must match exactly. The model checks the copied notice
by its SHA-256. A sheet with one static text stops as `notice-missing`
without its content being checked. After updating the golden VM's macOS,
compare the notice with that resource again. The procedure checks the window, sheet and enabled button
again before clicking once. An authentication prompt, unexpected UI or
uncertain click stops the check. A click alone never proves registration.
The procedure polls the input source list for a single enabled Titiq entry
(up to 50 observations at 0.2 second intervals). It never repeats installation
or approval. The stop phase distinguishes the checks before and after the
click, UI mismatches and failure to observe registration.

For checks that need both states, `setup_snapshot` reads one list and
reports the Titiq bundle and Hiragana mode separately. `setup_registration`
classifies this pair without requesting registration or sending keys.

| Titiq | Hiragana | Decision |
| --- | --- | --- |
| Enabled | Enabled | Check the selected mode and focused field before input |
| Disabled | Missing, disabled or enabled | Registration required |
| Missing | Missing | Registration required |
| Other combinations, duplicate entries, unknown state or list errors | | Stop |

Both fresh-install checks require a known initial state eligible for
registration. A missing enabled flag is reported as `unknown` and stops
the check. An enabled Hiragana mode alone cannot establish that Titiq is enabled.
The normal fresh-install check still waits for the bundle to become enabled.
Neither flag proves that a document accepts Japanese input.

#### Observation records (#221)

These records only observe. They never change a decision, the order of
steps, an exit status or the stop conditions. A failed read or record is
written as `unknown` or skipped, and is never a reason to stop.

`source-states.txt` has one line per observation:
`<point> titiq=<state> hiragana=<state>`. Each state is `missing`,
`disabled`, `enabled` or `unknown`. Read failures, duplicate entries and
missing attributes are `unknown`.

| Point | When | List |
| --- | --- | --- |
| `registered` | After a successful postinstall | Read once |
| `allow-wait` | While waiting for the sheet, when the states changed | Read by `guest/observe_sources.zsh` |
| `allow-<word>` | When the allow step returned a word (for example `allow-clicked`) | Read once, after the stop reason is settled |
| `enabled-wait` | When the states changed while waiting for registration | The list the gate read |
| `enabled-deadline` / `enabled-stopped` | When that wait ended without an enabled entry | The list the gate read |

An observation reads the list through `setup_observe_read`, which limits
the `tis_tool list` call to 2 seconds. The gate keeps its own reads.
`allow-wait` is observed only in the allow step, after the authentication
check. It runs at most every 2 seconds, and only while at least 4 seconds
remain. It is never observed between the two button checks and the click.

When the allow step stops, the phase names the reason with a fixed word.
The words are `auth`, `foreground`, `window`, `sheet`, `question-none`,
`question-multiple`, `question-not-list`, `question-mismatch`,
`question-error`, `notice-missing`, `notice-mismatch`, `buttons-count`, `buttons-mismatch`, `buttons-error`,
`disabled`, `timeout`, `click-unknown` and `ui-error`. Before #221 split
them, `question-count`, `question` and `buttons` covered several of these.
No screen text is saved.

`input-stages.txt` has one line per Japanese input proof:
`<document> select=<word> current=<word> typed=<word>`.

- `select` is `ok` or `failed`: whether the selection request succeeded.
- `current` is `hiragana`, `other` or `unknown`: the selected source, read back.
- `typed` is `japanese`, `latin`, `empty`, `other` or `unknown`: the kind
  of text that reached the blank document. It never contains the text itself.
  `e2e_textedit.zsh` judges the saved file, so a failed save and no input
  are both `empty`. `split_textedit.zsh` judges the composing text of its
  proof document.

A stage that did not run is `not-run`. A stage that ran without an answer
is `unknown`. Each check writes the line when the proof ends, and its EXIT
trap writes any line still pending, so every way out leaves one line per
proof. In the split check, a stop by the input source check just before a
key is sent leaves `typed=unknown`. The selected source and the text that reached the document
are judged separately. The pass condition is still the exact comparison
of the saved file.

Run `/bin/zsh -f tools/titiq_vm/setup_test.zsh` for the model only. This
checks the order, fail-stop behavior, question and button matching, and
registration deadline without launching a VM or interacting with the UI.
It also checks the observation points, the state and stage words, that a
broken observation changes nothing, and where the wait-time observation
runs.
It cannot verify the real window hierarchy or Japanese input. The separate
#221 diagnostic must retain its own one-run guard, access checks and
restricted collection. Never use the normal runner to launch that diagnostic.

Results in `tools/titiq_vm/out/<time>/` (git-ignored) include `result.txt`,
screenshots of the fixed example, the installer log and the input sources.
The guest compares every byte of the saved document locally, including
any trailing newline. It does not copy the document or include its contents
in failure messages. An unexpected confirmation sheet fails the check
without capturing its text or taking a screenshot of the sheet.

`processes.txt` records the Titiq and TitiqConverter PIDs after postinstall,
before typing, and on failure. A `pgrep` status of 1 means no process matched.
For the converter's GUI LaunchAgent, the file records the launch state, PID,
run count and last exit code or signal when available. A nonzero
`launchctl print` status means the service could not be queried. The script
does not export process arguments, the launchd dump, application logs or the
system log. On failure it also checks the app signature in `codesign.txt`.
A run takes about 80 seconds after the build.

## Type in three apps

```sh
tools/titiq_vm/typing.zsh --pkg=<Titiq.pkg>            # live conversion on, then off
tools/titiq_vm/typing.zsh --pkg=<Titiq.pkg> --live=on --repeat=5
```

Use this for everyday checks of typing. It starts from the *ready VM*, where
Titiq is already installed and enabled; an update has not asked for the confirmation so far. A
first installation, the confirmation and uninstalling are checked only from
`titiq-golden`, with [the check above](#run-the-check).

Each clone writes the live conversion setting, updates Titiq to the package
and checks that the installed app is the one in the package. Then, in
TextEdit, Chrome and Safari, it types a trial and the scenes of
[typing_scenes.txt](../tools/titiq_vm/guest/typing_scenes.txt), and compares
the whole field exactly, with any trailing newline. The web page is a local
file. `--scenes=<file>` takes another list in the same format; `?` as the
text only records what was typed.

Before the scenes it checks only that the app is in front, that Hiragana is
selected, and that the trial gives `あ`. The selected source can read back as
Hiragana while the app still gets Latin letters (#221), so the typed text
decides. If it is not `あ`, the script selects ABC and Hiragana again, up to
6 times.

| Answer | Meaning | What happens |
| --- | --- | --- |
| `PASS` | Every scene gave its text | |
| `FAIL` | Another text (in the trial too, such as `ああ`), text still being composed, an app that left the front during a scene, a failed update, a crash or restart of Titiq, or no answer once the update began | Never tried again |
| `ENVIRONMENT` | The clone ended before the update, an app did not open, or the trial gave only Latin letters or nothing | A new clone, 2 more at most (`--retries`) |
| `STOP` | A new clone would stop in the same way: no VM slot, the ready VM is not ready, another version stayed installed, or no scene has a text to compare | The whole run stops |

`ENVIRONMENT` is not a pass, and it does not prove that the package is
innocent: a package that cannot type at all also ends there. The exit status
is 0 for `PASS`, 1 for `FAIL`, 2 for `STOP` and 3 when only the environment
failed; `FAIL` comes first. A clone may take 15 minutes in the VM
(`run.zsh --limit`) and is then deleted. A clone that could not be deleted is
named in `summary.txt`, and the status is not 0. `summary.txt` has one line per clone, also for the replaced ones, with
the number of tries that each trial needed. Report both: why Latin letters
come out (#221) is not known, and it may be Titiq. Next to it, each clone's folder holds
`trials.tsv` (every trial), `results.tsv`, screenshots and `installer.log`.
`--trace` also collects Titiq's trace, from before the update on, and needs a
[package built for it](titiq_macos_signing.md).

`run.zsh` gives up copying the results after 2 minutes, for every script.

`/bin/zsh -f tools/titiq_vm/typing_test.zsh` checks these decisions without
a VM.

### The ready VM

`TITIQ_VM_READY` names it (default `titiq-input-qa-base-20261223`). Never
type in it or use it for anything but cloning. It was made on 2026-12-23
from a clone of `titiq-golden`: official Chrome 158 copied to
`/Applications`, a notarized Titiq package installed (103.0.0, SHA-256 `069e20fa…25bce`), its postinstall run
once more as in the check above, macOS's confirmation answered by hand,
ABC selected, then a restart. Its Titiq profile is empty.

Make it again in the same way after making `titiq-golden` again for a new
macOS, under a new name, and change the default. A newer Titiq needs no new
ready VM, because every clone updates it.

## Trace a combined commit in TextEdit

Use [split_textedit.zsh](../tools/titiq_vm/guest/split_textedit.zsh) with a
signed, notarized package. Choose the final argument to match the build.

| Argument | Build | Evidence |
| --- | --- | --- |
| `normal` | Standard input controller or Swift with `--define=TITIQ_SWIFT_INPUT=1`. Leave `TITIQ_SWIFT_TRACE` unset. | Screenshots, accessibility values and saved bytes |
| `trace` | Swift package built with `--vm-trace` below. Only for a disposable guest. | Same checks, plus a required, nonempty `trace.log` |

For `normal`, [select the controller before signing](titiq_macos_signing.md#select-the-input-controller).
For `trace`, run the following from the repository root. Check for an
accepted submission before stapling.

```sh
tools/release/macos_sign_notarize.zsh build --vm-trace
tools/release/macos_sign_notarize.zsh notarize --vm-trace --wait
tools/release/macos_sign_notarize.zsh staple --vm-trace
```

This keeps the diagnostic package and submission state under
`dist/vm-trace/`. Use `status --vm-trace` to check that submission.
Never distribute the package or install it on the host or golden VM.
The option enables Swift input, `TITIQ_SWIFT_TRACE=1` and
`TITIQ_DISPOSABLE_VM=1` together. The ordinary build forces the last
setting off even with a custom Bazel configuration. Build, notarization
and stapling check both CPU slices of the packaged input executable
for the trace file name, independently of the package name.

Omitting the final argument preserves the original `trace` check. The
argument controls recording in the guest. It cannot change the controller
in the package. Keep the build flags and package digest with each result.
Run each case once per fresh clone.

- `segment` uses MS-IME with live conversion on. Type `kyouhaiitenki`,
  Space, Ctrl+N, Return. Expect 今日はいい天気.
- `continue` uses Kotoeri with live conversion off. Type `kyouha`,
  Space, `i`, Return. Expect 今日はい.
- `undo` uses Kotoeri with live conversion off. Type `nihonn`, Space,
  confirm 日本, then Return, Kana twice, `h`, `a`, Return. Expect 日本は.
  Compare the committed, restored, after-h and after-a screenshots.
  In `trace` mode, a missing undo approval request also fails the check.
  A request alone cannot establish that the replacement succeeded.
- `returnfield` uses Kotoeri with live conversion off. Type `nihonn`,
  Space in document A. While 日本 is marked, open blank document B and
  return to A. Type `i`, Return. Check the converted and returned
  screenshots and verify that A saved 日本い and B stayed empty.
- `daily-off` and `daily-on` use Kotoeri with live conversion off and on,
  respectively. Run [everyday typing](#everyday-typing-in-textedit) with
  `recording=normal` for each setting.

- `group1-on` and `group1-off` use MS-IME with live conversion on and off,
  in `trace` mode only. They check whether TextEdit shows the timings of
  #252, #258 and #264. See [write timing in TextEdit](#write-timing-in-textedit).
- `group1_leave-on` and `group1_leave-off` type in `QALeaveA`, `QALeaveC`
  and `QALeaveD` in TextEdit as the `QAWLeave*` pages do in Safari (#284).
  The text at each step is fixed, so a lost or doubled composition fails.
  `trace_words.awk` adds `leave=stayed|edge|ended|inside|unknown` with the
  mark and selection reported right after the move. Only `stayed` makes the
  case a test of #284: with any other word it is still untested, also when
  the text matches.
- `group1web-*` does the same as `group1-*` in Safari pages, with a page
  that moves the mark (`QAWSplit`, `QAWBurst`, `QAWMove`), `group1web_leave-*`
  opens the `QAWLeave*` pages (#284) and `group1web_hold-*` the `QAWHold*`
  pages (#283), each with `-on` and `-off`. Screenshots of the display steps
  of the `QAWHold*` pages are copied to `display/`. Also put `tools/titiq_vm/trace_words.awk`
  (`--put=tools/titiq_vm/trace_words.awk`). See
  [write timing in Safari](#write-timing-in-safari).

- `scene-<name>-on` and `scene-<name>-off` run `guest/scene_<name>.zsh`
  with Kotoeri. See [other scenes](#other-scenes).

From the repository root, set `stage` to the directory holding `Titiq.pkg`
and `tis_tool` prepared as in [the standard check](../tools/titiq_vm/e2e_textedit.zsh).
Set `out` to a new output directory, `scenario` to one of the cases above
and `recording` to the applicable mode. Check the package digest against
the build record before running.

```sh
tools/titiq_vm/run.zsh --out="$out" \
  --put="$stage/Titiq.pkg" --put="$stage/tis_tool" \
  tools/titiq_vm/guest/split_textedit.zsh "$scenario" \
  "$(shasum -a 256 "$stage/Titiq.pkg" | awk '{print $1}')" \
  "$(shasum -a 256 "$stage/tis_tool" | awk '{print $1}')" "$recording"
```

The guest checks the input source and live mode before opening the
synthetic document. Both modes compare the saved file byte for byte
against the expected text and the accessibility values before and after
saving. An extra trailing newline fails. Check the screenshots for the
remaining marked text before Return. Exit 3 signals a mismatch. A setup
failure leaves the case unverified.

Only `trace` creates a private file in the guest's Library/Caches and
moves it to `trace.log` after saving. The diagnostic app only appends to
the existing, single-link regular file owned by the guest user with mode
0600 on a VirtualMac under `/Users/admin`. It checks Secure Event Input
before and after each host call and again at the log sink. A protected
observation cannot contribute ranges or lengths. Each line starts
with a process ID and sequence number. Match the reply lengths, requested
writes, IMK calls, reported ranges and outcomes in order. No additional
client queries are made for tracing. The trace excludes keystrokes and
text. Screenshots, accessibility values and the saved file contain the
synthetic sample. A normal return from a write does not establish that
TextEdit applied it. Compare these artifacts before interpreting the result.

### Everyday typing in TextEdit

Run the command above twice, once with `scenario=daily-off` and once with
`scenario=daily-on`. Use a fresh clone and a new `out` for each run. Pass
`normal` explicitly. System Events sends key codes in the guest. This
checks the TextEdit session and leaves physical keyboard behavior unverified.

The guest first selects Titiq Hiragana in a blank `QAProof` document,
presses Kana and types `nihonn`. Expect にほん with live conversion off
or 日本 with it on. If `QAProof-composing.ax` contains exactly `nihonn`,
the script writes `relogin.txt` and requests one guest reboot. This retry
applies only to `daily-off` and `daily-on` in `normal` mode. Record the
first attempt separately as unverified, then check `QAProofRetry-composing.ax`
for the expected Japanese text in a new blank document.

After Japanese input is confirmed, Esc must clear the document in at most
two presses. A missing confirmation sheet, wrong focus or unsuccessful
setup leaves the typing case unverified. Check `.safety-stop` for the stage
and `result.txt` for any diagnostic.

In a new `QADaily` document, follow the checkpoints in order. Compare each
`QADaily-<checkpoint>.ax` with its `.png`. Inspect the candidate list and
highlight during selection, the marked range before each Return and the
absence of a remaining mark after it.

| Keys | Checkpoints and expected text |
| --- | --- |
| `nihonn`, Space, Space | `typed` shows the same text as the proof. `converted` shows 日本 and `selected` shows にほん. |
| Return, `i`, Return | `committed` shows にほん. `extra` and `second-commit` show にほんい. |
| Eisu, `a`, Space, Delete | `latin` shows にほんいa. `space` adds one ASCII space and `deleted` removes only that space. |
| Kana, `a`, Return, Command+S | `japanese`, `entered` and `saved` show にほんいaあ. |

After Eisu, check `eisu-source.txt` for macOS ABC or Titiq Roman.
Any other input source leaves the case unverified. The script compares
`QADaily.saved` with the expected bytes,
`QADaily-entered.ax` and `QADaily-saved.ax`. Complete the visual checks even
when `result.txt` reports a match.

### Other scenes

A scene drives one kind of use and writes what it saw to `scene.txt`; most
of it has no expected text, so `result.txt` says unjudged.
Read `scene.txt`, the screenshots and the trace. Scenes run in `trace` mode
only. Besides the files above, put the scene and a compiled
[vm_tool.swift](../tools/titiq_vm/vm_tool.swift), whose header lists its
commands:

```sh
swiftc -O -target arm64-apple-macosx14.0 -o "$stage/vm_tool" tools/titiq_vm/vm_tool.swift
# and to run.zsh, for scenario=scene-learn-on:
#   --put=tools/titiq_vm/guest/scene_learn.zsh --put="$stage/vm_tool"
```

| Scene | What it does |
| --- | --- |
| `modes` | Eisu, Kana and the input menu, with and without a mark: source, menu bar and the next letter (#403, #411) |
| `roman` | Eisu and Kana in one call with other keys, with Titiq Roman as the Roman source |
| `burst` | か, Return and う in one call, and typing on over the candidate list (#258, #408) |
| `secure` | password fields of an application and a page, and secure input held by another process (#285) |
| `learn` | what is learned after a commit and then Delete, with a paste, a letter typed and deleted, both, or a visit to Finder between (#331, #415). Expected: `paste`, `pasteTyped`, `keep` and `click` learned; `delete`, `typed` and `ctrlDelete` forgotten, with `control=learned` |
| `window` | place of the candidate window at the edge and over a wrapped line; a mouse button held while the list changes (#238, #280) |
| `tools` | every item of the input menu that opens a window, and the word register's first value (#292, #295) |
| `webfocus` | a page that moves the focus, ends it, removes the field or sets its value during a composition; `ends` misses the end in a removed field |
| `webhistory` | Safari field changes, Return and navigation during composition ([#306](https://github.com/nissy/Titiq/issues/306)). See [Safari and learning](#safari-and-learning). |

`guest/uninstall.zsh` cancels the uninstaller's password sheet, then runs
its script with `sudo` and installs again (#311). Give it the package and
the setup files that `e2e_textedit.zsh` puts. The authenticated path and
the restart remain for a real Mac.

[trace_nested.py](../tools/titiq_vm/trace_nested.py) counts the IMK calls
that arrived and the events that ran inside an older run, in any trace.

#### Safari and learning

Run `scene-webhistory-on` and `scene-webhistory-off` in separate fresh
guests. Each page starts with `nihonn`. Check the page title in `scene.txt`
and the screenshot after the next word. In `trace.log`, find each
`QAHistory-<action>` and count only events from `0 0 press nihonn` until
just before its `-next` marker. Opening the page can trigger callbacks
from the previous field before the first key. The second word
is a separate explicit commit. A request to finish, an attempted write
and a text undo ID cannot establish that either history changed.

The navigation page goes from a file to a one-shot HTTP response on the
guest’s loopback interface. Count a process swap only with evidence for the
same tab in `navigation.txt`. A new page title by itself is insufficient.
The standard trace does not probe private methods or report learning.
Use the [session test](titiq_input.md#when-an-input-source-says-not-to-save)
to check the two histories independently of the browser.

## Run tests that open windows

```sh
tools/titiq_vm/xctests.zsh [--dev=<label>]... <label>...
```

runs Bazel `swift_test` targets that open windows (tag `shows_windows`, the
settings window's tests) in a throwaway VM instead of on this Mac;
`tools/check.zsh` calls it for the affected ones. It builds them here with
the options and output bases of `check.zsh` (`-c opt`, and the developer
build for each `--dev`), copies each test binary and Xcode's XCTest
runtime (from `Platforms/MacOSX.platform/Developer`: the VM has no Xcode)
into the VM, runs them one after the other as the logged-in user, over SSH,
at most 300 seconds each as `bazel test` (`guest/xctests.zsh`), and copies
back one folder per build (`opt`, `dev`) and test with its log and
the files it wrote (`TEST_UNDECLARED_OUTPUTS_DIR`, such as the settings
snapshots), and `summary.txt` with one PASS or FAIL line per test. The
copy is about 45 MB per test and 70 MB of XCTest; the VM adds about 1 to 2
minutes.

A PASS requires a zero exit status and a complete, successful XCTest
suite with at least one test. If a Swift Testing run follows, it must
also finish successfully. Its zero-test summary alone cannot prove that
XCTest passed. Check each bundle's `test.log` for the failing step.
`tools/check.zsh` also runs `tools/titiq_vm/xctests_test.zsh` locally
with sample results, even with `--no-vm`.

### Write timing in TextEdit

`group1-on` and `group1-off` confirm Japanese input as `daily-*` do, then
use three new documents. Before each one the guest adds the line
`0 0 doc <document>` to the trace.

| Document | Keys | Expected | Question |
| --- | --- | --- | --- |
| `QASplit` | `kyouhaiitenki`, Space, Ctrl+N, Return | 今日はいい天気 | #252: is the second half written after the first? |
| `QABurst` | `nihonn`, Space, then Return and `a` in one call, Return | 日本あ | #258: does `a` arrive inside the commit's write? |
| `QAUndoBurst` | `nihonn`, Space, Return, then Kana twice, `h` and `a` in one call, Return | 日本は | #258: does a key arrive inside the UNDO request? |

The guest keeps its observations, screenshots and saved copies in a folder
that stays in the guest, and compares each saved document with the expected
text byte for byte. Only a fixed word leaves the guest, in `text-words.txt`:
`match`, `doubled` (the expected text followed again by one of its own
endings), `prefix` (only a beginning of it), `longer`, `shorter` or
`differ`, with the UTF-16 lengths of the saved and the expected text
(`saved16=`, `expected16=`), as the trace counts its halves. Around the keys
it sends in one call, the guest also adds `0 0 burst begin` and, after
observing their result, `0 0 burst end`; `0 0 saved` as soon as the file on
disk holds the document (not at all if it never does; group1 saves
from the menu, since the Command-S key would resume the held second half),
and `0 0 end` once its text is judged, before the
next document deactivates it. On the host, judge the trace:

```sh
awk -f tools/titiq_vm/trace_words.awk "$out/text-words.txt" "$out/trace.log"
```

The checker reads the trace as the runs of `Executor.run`, which can
nest. A run starts with an event of an initial kind (`key`, `activate`,
`cursor` and the like), alternates `step <effect>` with the event that is
its result, and always ends with `step finish`, `idle` or
`openEmptyWordRegister`. An initial event that arrives while a run waits for
the result of its effect is a nested run inside that effect. It prints one
line per document:

- `tail=written|late|waiting|lost|doubled|unknown` (#252), only when the
  first half's write ended `confirmed` or `prefix(…)` and the document
  ended: `waiting` when the edit still holds the second half when saved
  (`state=…/remainder` or `…/unlocated` on the last line of the document's
  own field before `0 0 saved`); otherwise `written` when the text matched
  after the second half's write was confirmed, `late` when it matched and
  that write ended otherwise, `lost` for `text=prefix` whose length is the
  first half's insert, and `doubled` for `text=doubled` whose length is the
  expected text plus the second half's mark. It is `unknown` when the
  state changes between `0 0 saved` and `0 0 end`, when a line of another
  field comes before the end, when the second half's write was attempted
  more than once before the save (a plan that was not attempted, as
  `Outcome.attempted` says, can repeat while the edit holds it), or when
  the save was not confirmed. `waiting` needs no attempted write.
- `nested=<effects>|none|unknown` (#258): the effects that keys between the
  burst markers arrived inside, joined with `+`. IMK reports modifier keys and clicks as
  `imk.handleEvent` too, so such a report inside an effect without Titiq's
  key run right after it makes the word `unknown`: `write-before-permit` and `write-after-permit`
  (a commit's write before and after `write.issued`; together the interval
  from `step write` to its `event wrote`), `undo`, `prepare-undo`,
  `mark-write` or `other`. `none` needs the burst markers, as many key runs
  started between them as keys sent in the one call (2 for `QABurst`, 4 for
  `QAUndoBurst`), the effect in question between them (the commit's write
  that reached `host.insert`; the UNDO request replied with `sent=true`)
  and `text=match`.
- `moved=none|reported|unknown` (#264): the first mark that TextEdit reports
  in a later run than our last `setMark`, with another length, or at another
  location than the previous such report since the last commit, while the
  text matched. `none` needs at least one location compared. Within the run
  of our own `setMark`, IMK can still report the mark before it, so those
  answers are not compared, and neither are later answers in the same run.
  A `setMark` that did not end leaves no length to compare.

Each word is `unknown` when the trace has another process, a gap in its
sequence numbers, a run that does not end, a result without its effect, an
event of a kind the checker does not know, or not the steps the question
needs. Titiq writes nothing while Secure Event Input is on or past 4 MiB,
without a gap in its numbers; the guest refuses a trace of 4 MiB, but a
protected interval cannot be seen. `trace_words_test.zsh` holds model traces
for every word, and checks that the product still writes the trace words
the checker reads and that every event and answer it is traced as is
classified (the cases of `Focus`, `Input`, `Addressed` and the answers, #362).

These runs send keys with `osascript` and record a trace, which changes the
timing. A `nested=none` result does not show that a physical key can never
arrive inside a write. A deliberate move of the mark (#264) needs the Safari
pages below.

### Write timing in Safari

`group1web-on` and `group1web-off` confirm Japanese input in TextEdit as
`group1-*` do, then type in local pages in Safari, one page per document,
written to the folder that stays in the guest. Documents ending in `T` use
a `textarea`; those ending in `E` a `div` with `contenteditable` and
`role="textbox"`, which macOS reports as a text area.

| Document | Keys | Expected | Question |
| --- | --- | --- | --- |
| `QAWSplitT`, `QAWSplitE` | as `QASplit` | 今日はいい天気 | #252 |
| `QAWBurstT`, `QAWBurstE` | `nihonn`, Space, then Return and `a` in one call, Return | 日本あ | #258 |
| `QAWMoveE` | `n`, then the page puts X before the composition; `ihonn`, Space, Return | X日本 | #264: does Titiq write over a mark that the page moved? |
| `QAWMoveT` | the same in a `textarea` | X日本 | #264, observed only: WebKit may end the composition instead |
| `QAWLeave{A,C,D}{T,E}` | the page holds 前後 with the caret between; `kyou`; (A) Finder and back, Right; (C) Finder and back, a click below the text; (D) the click at once; `i`, Return | い before 後; with live conversion the whole converted again | #284: does a key typed after the caret leaves a composition that stays replace it? |
| `QAWHoldCand{T,E}`, `QAWHoldReturn{T,E}`, `QAWHoldUndo{T,E}` | as `QASplit` up to Ctrl+N; then Space and Return, Finder and back then Return, or Return, Kana twice and Return | 今日はいい天気, or the candidate shown; `hold-words.txt` says that 今日は stays once, that the first half was held (`held=3`) and that Undo was asked for | #283 with the first half held: candidate change, return to the field, Undo |

A page writes no text anywhere. Its title, which is the window's name,
reports only events: an update number, focus, whether it is composing, the
number of composition ends, and on the `QAWMove*` pages whether it put X
before the composition (`inserted`, after the first composed text is in the
field, before the next key) and whether the composition went on after that
(`insertcomp`). The guest reads the field's text through accessibility as
in TextEdit. In Safari, each call that sends keys waits until
`trace_words.awk -v settle=<n>`, put in the guest with the package, finds
as many more keys in the trace as it sent and no run open, so their runs
have ended and the count before the next call is settled. A trace that
cannot be read as runs stops the check as `unreadable-trace`. Runs belong
to Titiq, not to a document: one still open when the next document starts
carries over, and that document's words are then `unknown`. Nothing is saved:
`0 0 saved` follows the last Return once it has been handled so, the text
is read and the title shows the field still focused. The page's words come
from a title newer than the one before Return, once the composition has
ended; otherwise they are `-`. A Return that
Titiq consumes without a change still shows in the trace. So the Safari
words rest on the text shown, not on a file. A run that stops early still
collects the trace recorded so far, which holds no text, and records the
stop in `.safety-stop`, also when a command fails inside a function: zsh
5.9 skips the EXIT trap then, so a ZERR trap does the same once.
`text-words.txt` adds the page's `inserted=`, `insertcomp=` and `ends=`,
and `marker-lost` when the text is the expected one without X.

`trace_words.awk` keeps, in one table, what each document checks, and judges
the Safari `Split` and `Burst` pages as their TextEdit counterparts. It adds:

- `QAWMoveE moved=none|reported|replaced|unknown`: as in TextEdit while X
  stays (`text=match`); `replaced` when X is gone (`marker-lost`), the
  composition went on after X with a single end (WebKit may end it later
  than the page's next tick) and the application reported the mark at
  another location, not only with another length;
  otherwise `unknown`. In every document, an empty mark reported while ours
  is set means the application ended the composition: it is not a move,
  and `moved` is then `unknown` rather than `none`.
- `QAWMoveT mark-moved=yes|no|unknown`, with the page's words, for the
  record only.

To run another script in a throwaway VM:

```sh
tools/titiq_vm/run.zsh [--put=<file>]... [--out=<dir>] [--wait=<s>] [--keep] \
  <guest script> [args...]
```

The script runs with zsh as `admin` over SSH in `~/titiq_vm/in/`, next to
the `--put` files, with `TITIQ_VM_OUT` naming a folder that is copied back
to `--out`. Exit status 100 asks for a restart of the VM and a second run
(`TITIQ_VM_PASS` is then 2). Run commands directly, not through
`launchctl asuser`, which fails over SSH. `--keep` leaves the stopped clone
for a look with `tart run <name>`; delete it with `tart delete <name>`.

macOS runs at most two macOS VMs at once. `run.zsh` fails when two run
already, or waits up to `--wait` seconds for one to stop.

## Security

- The password `admin` is known to everyone who uses these images. The VMs
  are on Tart's NAT network, which only this Mac reaches, and SSH in the
  golden VM accepts only the key.
- Each VM gets its own `known_hosts` file in
  `~/Library/Application Support/titiq-vm/`, deleted with the VM;
  `~/.ssh/known_hosts` is not used. The host key is taken on the first
  connection to a VM and checked on every later one.
- SIP is on and Gatekeeper is on in the golden VM. The TCC permissions above
  are given to `sshd-keygen-wrapper` in the VM only.
- No folder, clipboard or audio is shared between this Mac and a VM. Files go
  in and out with `scp` only.
- Tart's VNC (`--vnc-experimental`) is not used: its server listens on every
  network interface of this Mac, not only on localhost.
- The VMs run without a window (`tart run --no-graphics`), except during
  `make_golden.zsh grant` and `finish`.
