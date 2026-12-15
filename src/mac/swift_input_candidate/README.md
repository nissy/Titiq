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
