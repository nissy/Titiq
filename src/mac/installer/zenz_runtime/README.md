# macOS Zenz runtime assets

The Zenz-enabled macOS package embeds the following runtime under
`Mozc.app/Contents/Resources/ZenzRuntime`:

```text
ZenzRuntime/
├── mozc_zenz_scorer
├── models/
│   └── zenz-v3.2-small-Q5_K_M.gguf
└── licenses/
```

`mozc_zenz_scorer` is built by Bazel as one Universal Mach-O executable
(`arm64` and `x86_64`, macOS 12.0). It links llama.cpp statically
(`MODULE.bazel`: `llama_cpp`, `bazel/BUILD.llama_cpp.bazel`) and runs the
model in its own process, on the GPU (Metal) where it can and on the CPU
otherwise. It serves the private per-user Unix-domain socket and starts no
other process. The GGUF model is architecture-neutral.

The model is staged locally and is intentionally excluded from Git:

```text
models/zenz-v3.2-small-Q5_K_M.gguf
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

`patches/llama-server-mozcot-dual-liveness.patch` is not used on macOS. It
stays here because the Linux overlay (`src/unix/zenz_runtime`) and the
Windows x64 `llama-server.exe` provenance
(`src/zenz_runtime/llama_runtime.lock.json`) refer to it.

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

`--define=macos_zenz_runtime=1` puts the model into the package. Without it,
a clean checkout builds without referring to the Git-excluded model.

For an installable, signed and notarized package use
`tools/release/macos_sign_notarize.zsh`, which also sets
`--define=MOZCOT_INSTALLABLE=1`. See
[macOS installer regression tests](../../MOZCOT_MACOS_INSTALL_TESTING.md).

## Verify the final package

`verify_release_package.zsh` verifies the expanded final `.pkg`, not the
Bazel inputs:

```text
Distribution minimum macOS and architecture policy
ZenzRuntime contents: exactly the scorer, the model and the licenses
model and license identities
Universal Mozc / mozc_zenz_scorer executables, macOS 12.0 on both slices
system-only scorer dependencies
tokenizer compatibility marker on both scorer slices
nested code signatures
one native request to the packaged scorer over the production Unix-domain
wire protocol, with a sampled socket audit
```

```bash
mac/installer/zenz_runtime/verify_release_package.zsh \
  bazel-bin/mac/Mozc.pkg \
  "$HOME/Downloads/mozcot-zenz-package-audit"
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
