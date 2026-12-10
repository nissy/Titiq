# Secure Offline Guarantee

## Goal

This fork is designed to operate as an offline Japanese IME.

Mozc runtime processes should not initiate Internet communication during normal
IME operation.

## Runtime network policy

Mozc runtime binaries must not initiate outbound Internet communication.

This includes:

- cloud conversion
- usage statistics upload
- crash report upload
- auto-update
- online dictionary update
- online suggestion service
- remote configuration fetch
- telemetry
- opening external URLs from Mozc runtime processes

## Local-only design

This fork uses local resources for normal IME operation:

- local system dictionary
- local user dictionary
- local user history
- local settings
- bundled local Zenz scorer, runtime, and model when Zenz support is included

Input text is processed locally.

## macOS offline verification

For macOS Zenz-bundled builds, Mozc communicates with its scorer through a
private, per-user Unix-domain socket. The scorer runs the model in its own
process (llama.cpp linked in) and opens no network socket; it starts no
`llama-server`.

The macOS-specific checks include:

- `python3 tools/check_macos_offline_source.py` for selected macOS/shared
  runtime source contracts;
- `python3 -m unittest discover -s tools/tests -p 'test_macos_offline_audit.py' -v`
  for the guard's regression cases;
- `src/mac/installer/zenz_runtime/verify_release_package.zsh` for the final
  unpacked PKG, including a native scorer inference probe and sampled `ps` /
  `lsof` socket audit of the scorer and descendants.

The sampled socket audit records no prompts or model outputs and rejects
any observed IP socket. It is **not an OS-enforced egress block**,
may miss short-lived connections, and does not cover every installed Mozcot
process. Native Intel verification and installed full-IME audits are separate
release requirements. Build-time dependency/model downloads are not treated
as installed-IME runtime communications.

See [macOS offline audit contract](macos_offline_audit.md) for the detailed
scope and limitations.

## Usage statistics and crash reports

The usage-statistics and crash-report option inherited from upstream is removed
from the administration and configuration dialogs.

The default `StatsConfigUtil` implementation is fixed to the null implementation
in this fork. Usage statistics cannot be enabled through the normal runtime
path.

## Build-time network access

Building from source may require network access to download build dependencies.

This is separate from runtime behavior of the installed IME.

## Local data protection

Offline operation means that the IME does not send input data to external
servers.

Local data protection is a separate concern. User dictionary, user history, and
settings are stored on the local machine. Users who need stronger local data
protection should enable OS-level disk encryption such as FileVault.
