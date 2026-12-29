# macOS Zenz runtime assets

The Zenz-enabled macOS package embeds the following runtime under
`Titiq.app/Contents/Resources/ZenzRuntime`:

```text
ZenzRuntime/
├── titiq_zenz_scorer
├── models/
│   ├── rinna-japanese-gpt2-xsmall-Q8_0.gguf
│   └── zenz-v3.2-small-Q5_K_M.gguf
└── licenses/
```

`titiq_zenz_scorer` is built by Bazel as one Universal Mach-O executable
(`arm64` and `x86_64`, macOS 12.0). It links llama.cpp statically
(`MODULE.bazel`: `llama_cpp`, `bazel/BUILD.llama_cpp.bazel`) and runs the
model in its own process, on the GPU (Metal) where it can and on the CPU
otherwise. It serves the private per-user Unix-domain socket and starts no
other process. The GGUF model is architecture-neutral.

Both models are staged locally and excluded from Git:

```text
models/zenz-v3.2-small-Q5_K_M.gguf
models/rinna-japanese-gpt2-xsmall-Q8_0.gguf
```

## Source contract

The scorer's llama.cpp is built from the exact source below:

```text
Repository:
https://github.com/ggml-org/llama.cpp.git

Tag:
v0.7.0

Commit:
620d2225cc436ab0b001e3200e590e3b286ef9ab
```

Bazel checks the source archive against its pinned SHA-256 and applies the
tracked compatibility patch:

```text
patches/llama-vocab-gpt2-small-japanese-char.patch
SHA-256:
6db5c11b2da8415d6b37200ec6aa4f3fdcdde8efb1e7a71375fe331a7b0e829a
```

The patched `src/llama-vocab.cpp` identity is:

```text
3a65249edbcaf4a21742e44f89a2be810a75e53c892bb5905e1a5dc71227184d
```

The patch classifies the model tokenizer pre-tokenizer
`gpt2-small-japanese-char` as the llama.cpp GPT-2 vocabulary pre-type.

The pinned model source is:

```text
Repository:
Miwa-Keita/zenz-v3.2-small-gguf

Revision:
c67e03e07d215c869f591b274c1631170d3e11fe

Remote filename:
ggml-model-Q5_K_M.gguf

Packaged filename:
zenz-v3.2-small-Q5_K_M.gguf

SHA-256:
29c223d4c23327b80fd13ebb5ab2555057a46317997d5da391584ffbef0db673
```

## Stage the model

From the repository root, download the pinned revision:

```bash
src/mac/installer/zenz_runtime/stage_model.zsh
```

or copy a local file:

```bash
src/mac/installer/zenz_runtime/stage_model.zsh "$HOME/path/to/zenz-v3.2-small-Q5_K_M.gguf"
```

Either way the file must have the pinned SHA-256, and the staged copy must be
ignored by Git.

Also stage rinna. Use Python 3.12 for the isolated converter. It downloads
the original [MIT-licensed weights and SentencePiece vocabulary](https://huggingface.co/rinna/japanese-gpt2-xsmall/tree/8e91527b3276e0565154935e84a08bf0137ed99f),
checks both source hashes and recreates the GGUF using the FP16 intermediate
and Q8_0 quantization. The local-file alternative requires only the exported
GGUF. Both routes check the same output hash in `rinna_model.zsh`.

```bash
PYTHON=python3.12 src/mac/installer/zenz_runtime/stage_rinna.zsh
# Offline alternative
src/mac/installer/zenz_runtime/stage_rinna.zsh /path/to/rinna-japanese-gpt2-xsmall-Q8_0.gguf
```

The extra 42,196,736 bytes are for CPU scoring of ordinary conversions.
No model download is performed by the installed app. See
[the scoring conditions](../../../../docs/titiq_rinna.md).

## Build a Zenz-enabled Universal macOS package

After staging:

```bash
cd src

bazelisk build \
  --config=oss_macos \
  --config=release_build \
  --macos_cpus=x86_64,arm64 \
  --define=macos_zenz_runtime=1 \
  //mac:package
```

`--define=macos_zenz_runtime=1` puts both models into the package. Without it,
a clean checkout builds without referring to the Git-excluded models.

For an installable, signed and notarized package use
`tools/release/macos_sign_notarize.zsh`, which also sets
`--define=TITIQ_INSTALLABLE=1`. See
[macOS installer regression tests](../../TITIQ_MACOS_INSTALL_TESTING.md).

## Verify the final package

`verify_release_package.zsh` verifies the expanded final `.pkg`, not the
Bazel inputs:

```text
Distribution minimum macOS and architecture policy
ZenzRuntime contents: exactly the scorer, both models and the licenses
model and license identities
Universal Titiq / titiq_zenz_scorer executables, macOS 12.0 on both slices
system-only scorer dependencies
tokenizer compatibility marker on both scorer slices
nested code signatures
one native v3 sentence check against the packaged scorer over the production
Unix-domain socket, with a sampled socket audit
```

```bash
mac/installer/zenz_runtime/verify_release_package.zsh \
  bazel-bin/mac/Titiq.pkg \
  "$HOME/Downloads/titiq-zenz-package-audit"
```

The package probe sends a fixed synthetic target, `テスト`, using the
[client's sentence-check format](../../../session/zenz_unix_socket_client.cc).
It checks the reply header (including version, kind and generation), status
and size bounds. The generated value must be empty. The shared token decoder
must return the exact target bytes followed by one end-of-text entry.
Token boundaries need not coincide with UTF-8 characters. Older probes that
sent a v1 generation request are unsuitable for this scorer (see
[#156](https://github.com/nissy/Titiq/issues/156)).

Run the same signed package on both Apple Silicon and Intel before claiming
native coverage on both. Checking the two Universal slices on one host does
not exercise the other processor. The protocol tests use a local socket pair
and do not require a running scorer. Run them from `src/`:

```bash
bazelisk test --config=oss_macos --config=release_build //zenz_scorer:package_probe_test
```

The verifier refuses the native request if another Zenz scorer is already
accepting connections on the production socket. The request runs under
`tools/macos_offline_socket_audit.py`, which samples `ps` / `lsof` and fails
on any IPv4 / IPv6 socket of the scorer or of a process it starts. This is a
**detection gate, not an outbound firewall**.

Run the macOS source gate and its regression tests from the repository root:

```bash
python3 tools/check_macos_offline_source.py
python3 -m unittest discover -s tools/tests -p 'test_macos_offline_audit.py' -v
```

See the [macOS offline audit contract](../../../../docs/security/macos_offline_audit.md).

## Updating the llama.cpp pin

Do not replace the pin with a moving branch or unverified `HEAD`. A
llama.cpp update is a separate audited change: update `LLAMA_CPP_COMMIT` and
the archive SHA-256 in `MODULE.bazel`, check whether the tokenizer patch is
still needed, follow upstream source changes in `bazel/BUILD.llama_cpp.bazel`,
update `src/zenz_runtime/llama_runtime.lock.json`, and verify the package on
Apple Silicon and Intel.
