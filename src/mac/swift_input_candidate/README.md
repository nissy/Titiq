# Swift input controller replacement candidate

**Scope:** manual candidates only. The shipped Titiq app, installer, launch
configuration, and ordinary IMK controller are unchanged. The default
`swift_input_candidate_bundle` main returns unavailable; its SDK controller's
normal initializer receives neither an edit endpoint nor a display.

## Replacement decision

Swift is the chosen implementation for the macOS input controller. The
existing controller remains the shipping default until the native acceptance
below and the release quality gates are met.

Reuse the [IMK server lifecycle pattern](../main.mm), not the shipped entry
point with its registration, renderer, or converter startup. Do not reuse
the old controller, Mach service lookup/start, or Client history replay.
[Swift's lifecycle](../lifecycle_trial/Lifecycle.swift) owns the decision to
edit, including the current field and operation ticket. The
[SDK bridge](Controller.mm) observes the host and performs the authorized
setter; Mozc owns conversion, not permission to write into an application.
Display is not selection or commit. The [input rules](../../../docs/titiq_input.md)
and [quality criteria](../../../docs/titiq_quality.md) still apply.

[ProductPort](ProductPort.mm) accepts only an already system-admitted peer
for the existing Prepared path. The public entry rejects missing and local
fixture proof. The default candidate has no working issuer or handoff into
that path. Keep not-sent, valid reply, and unknown outcome distinct: never
retry, restore past editing state, or issue a follow-up cleanup request for
an unknown delivery. A lost connection must not silently fall back to the
shipped transport.

## Three levels of evidence

| Level | What it can establish | What it cannot establish |
| --- | --- | --- |
| Owned application fixture | [LiveEditor](LiveEditor.mm) calls the shared Swift/SDK controller directly using synthetic key events, a real local Mozc session and an owned offscreen text view. The separate local AF probe can exercise request/reply semantics and edit effects with a fixture-only peer. | Native IMK routing, ownership of an external Cocoa client, or release peer trust. A previous Session output is not proof of content, selection, or drawing observed in the editor. |
| Native IMK metadata only | With the manual build opt-in and explicit guarded entry, [CocoaBindingMain.mm](CocoaBindingMain.mm) uses public IMK callbacks and records only flags about observed construction, activation, deactivation and close. It is a direct SDK subclass, without Swift or an edit endpoint; its handlers do not read or write the document. | Callback delivery is not established by syntax or linkage. Even a matching callback object or local responder does not identify the actual external input field or authorize edits. |
| Supported native client and production path | A separately approved disposable macOS session must prove the candidate/server's connection to one known compatible field, its lifecycle, and the effects of a genuine input operation. Production also requires the intended signed peer and existing [quality gates](../../../docs/titiq_quality.md). | One verified field or action does not establish support for other clients, features, installation/upgrade, or normal release readiness. |

Host and peer admission are independent. For a first native edit, require
positive evidence of the same supported field, current mark/selection and
UTF-16 range, relevant revision and protection before offering the edit, and
verify the resulting mark/body/caret separately. A setter returning is not
proof of reflection. If these facts cannot be established, do not read
unknown body text, supply context or infer a writable range. Preserve the
existing protected-input contract: a demonstrably continuous owned mark may
only continue under existing restrictions, without new surrounding text or
learning; an uncertain or stale mark is not permission to continue.
See [editing across fields](../../../docs/titiq_input.md#editing-across-input-fields-on-mac)
and [text and privacy](../../../docs/titiq_quality.md#本文とプライバシーを守る).

## Separate signed-helper experiment

The manual `swift_input_candidate_closed_xpc_bundle` packages an app and
nested converter under the separate `.SwiftCandidateIPC` identity, without
an input source. Its default roles do not start XPC or Mozc. The opt-in
[source](closed_xpc/ControlHello.mm) checks fixed role requirements from the
bundle, an independent Team pin for Developer ID Application, and both real
peers. Named XPC is for bootstrap only. Use one anonymous connection per
flight and a single-use grant per step. Bind each step to the same generation
and Mozc session, a fresh request ticket, and the original deadline. A
missing pin, mismatched role, invalid reply or expiry does not open another
path. The fixed Mozc trial uses the shared request evaluator and returns
actual outputs to the same Swift bridge, but its host is synthetic and
it cannot issue product admission or open a real IMK field.
[ZIP inspection](closed_xpc/inspect_bundle.py) is not signing, trust or
runtime evidence. The local AF probe is not a fallback for this design.

## When to move on

Start with one supported, owned empty field and one ordinary `a` then Return
case: one reflected mark, one reflected insertion, cleared mark, correct
caret, and no cross-field write or duplicate. Before enabling that edit,
prove native owner/lifetime and field observation on the same server; if
callback binding or supported field evidence is missing, stay closed.
Verify signed Mozc admission separately before a product handoff; a local
fixture or metadata-only observer cannot substitute. Missing or unrun checks
stay open in [#139](https://github.com/nissy/Titiq/issues/139). This decision
does not authorize launch, input-source registration, signing, or deployment.

Defer the separate [Space improvement (#210)](https://github.com/nissy/Titiq/issues/210)
until native acceptance. Wiring the existing Space behavior remains part of
the Swift replacement.
