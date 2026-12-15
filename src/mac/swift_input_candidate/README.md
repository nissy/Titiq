# Swift input controller link candidate

This manual artifact is not an input source to install or run. Its executable
returns unavailable, without an IMK server, renderer service, input-source
registration or converter. The bundle identity, modes and resources are a
packaging check, not advertised feature parity. The current Titiq bundle,
installer, launch configuration and main entry are not modified.

The added SDK controller uses the proper initializer for a real SDK server and
routes supported events through the single shared Swift lifecycle only if
supplied with an admitted port. This composition root does not yet supply one.
The bridge forwards input-mode identifiers and candidate row/ticket facts with
the current client. It doesn't guess policy or use the previous IMK controller.
Only the two modeled modes can enter the Swift transition; even those need a
confirmed session/host before Swift changes its mode. Other input-source modes,
persistent settings, candidate placement and callbacks from a real window,
input protection and the ordinary application path remain unverified.

Before wiring a runtime port, provide an independently admitted peer endpoint
bound to a server process/generation and session. The existing launchd lookup
and PID checks do not prove a non-autostart connection or stable server
generation. Missing capability must not cause lookup, start, fallback or
replay. SDK class linkage and plist resource checks cannot prove launch, real
IME behavior, peer identity, response timing, signing or notarization.

The candidate-only ProductPort assembles an already system-admitted peer into
the shared Client prepared-edit path. It never obtains proof from a string,
PID, local fixture or service lookup. There is no system-proof issuer, and the
unregistered bundle/main does not link or run this port yet. The manual SDK
probe links it only to check that missing and local-harness admission are both
rejected before opening a Session, even after a fresh private local handshake.
It supplies no evidence that an installed or signed helper can be admitted.

The separate manual swift_live_editor target links the same Controller and
supplies a local SessionHandler endpoint, an offscreen NSTextView, and a
detached candidate view in a never-ordered window. It invokes handleEvent
with physical-key NSEvents; it does not send events to the OS or open the
candidate bundle. LiveEditorChecks.inc is reproduced by extract.py from
the unchanged legacy fixture and matcher source. The first milestone is
the existing space_with_live_conversion_off case, not acceptance of the
full old suite. A previous or raw Session candidate is not evidence of a
new published list. No production connection or registration is added.

## Closed helper packaging candidate

The separate manual `swift_input_candidate_closed_xpc_bundle` target nests one
application-scoped XPC bundle using rules_apple's `xpc_services` support. Both
use IDs under the separate `.SwiftCandidateIPC` namespace; the existing app,
existing manual candidate and legacy Converter/LaunchAgent are not involved.
The container has no input-source metadata and shares the original candidate's
unavailable entry point. The new helper returns unavailable too, without
an XPC listener, peer requirements, profile access, or a conversion engine.

`closed_xpc/inspect_bundle.py` reads a built ZIP and inspects the two Mach-O
files without executing them. It checks packaging/IDs and link boundaries, not
signing, launch, XPC admission, deployment or typing parity. A Mach-O linker
code-directory load command is reported separately, never as trust evidence.
Do not install or run this candidate. A real transport requires an approved
release role policy and an authenticated control HELLO. The private,
unwired admission adapter now holds an acknowledgement on the same
verified descriptor in a non-editing receipt. It has no system-proof
issuer, descriptor-export method, or transition into Prepared. The
shared TQPF framing does not itself confer trust.

The same private control owner can consume that receipt to take one
non-editing peek on its descriptor. Extra data, EOF, observation errors,
authority loss or expiry yield no snapshot. Would-block proves only that no
data was readable at that instant. It cannot rule out a later old or early
reply, including one with the expected next sequence. Before future
promotion, independently bind replies to the current request, not merely a
predictable sequence or a pre-send peek. No new data framing or output
acceptance is added here.

## Dedicated helper: one-request evaluation

The fixed-endpoint manual probe now uses the candidate's shared
PreparedSessionEval boundary for real SessionHandler evaluation. It checks
the prepared request kind and bound Session ID before evaluating once,
then exposes only a reply with the matching ID (or the newly created ID).
The fixture still owns profile/setup, exact a/Return order, the stream,
failure injection and evidence. The existing Prepared client still owns
response validation. There is no new transport, retry, sign/launch path,
or evaluation dependency in either closed packaging executable.

The manual fixed-endpoint probe and ProductPort use the same already-prepared
SendPreparedInput projection: a missing or wrong Session yields no send and
clears output, and the three delivery receipts remain distinct. The probe
continues to count and independently observe its own wire and AppKit events.
Its manual admission still cannot open ProductPort's public product path.
