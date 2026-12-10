# Mozcot Zenz llama.cpp runtime lock

This is a **checked, explicit pin**, not a moving upstream dependency. It
records the llama.cpp revision that the macOS scorer builds with Bazel, the
Mozcot patches and the Zenz model. It does not update anything by itself.

**Authoritative current release pin:**
`src/zenz_runtime/llama_runtime.lock.json`.

## Read-only integrity audit

```sh
python3 tools/zenz_runtime/runtime_lock.py check
python3 -m unittest discover -s tools/zenz_runtime -p 'test_*.py' -v
```

The check verifies the tracked tokenizer and dual-liveness patches, and the
current pinned versions/hashes in the macOS Bazel llama.cpp pin
(`MODULE.bazel`), the macOS model staging and package verification scripts,
and the macOS source README. It is **read-only**, runs on any Python 3.10+
system, and needs no external packages.

## Updating llama.cpp in a future change

1. Use a **new branch** and audit an exact upstream release tag/40-character
   commit, security fixes, required tokenizer patches, license and build
   compatibility. Never use moving `HEAD` as a release pin.
2. Build and verify the macOS scorer and package; compare model outputs and
   latency against the tracked version.
3. Change the upstream and hash entries in
   `src/zenz_runtime/llama_runtime.lock.json`. Recompute patched-source hashes
   from the exact target commit and named patches; do not infer them from
   earlier commits.
4. Preview the pinned-text updates (does not write):

   ```sh
   python3 tools/zenz_runtime/runtime_lock.py sync --diff
   ```

   If correct, apply **only the controlled current-pin replacements**:

   ```sh
   python3 tools/zenz_runtime/runtime_lock.py sync --write --diff
   python3 tools/zenz_runtime/runtime_lock.py check
   ```

   A patch hash mismatch aborts before any replacement.
5. **Manually review and update** release-specific documentation, especially
   the macOS README and `THIRD_PARTY_NOTICES.md`. The sync tool updates only
   explicitly recognized current pins, **not prose or test claims**.
6. Run the check and tests again, then build, sign and verify the PKG.

The `Zenz runtime lock integrity (read-only)` GitHub workflow runs the same
checks. It does **not** mutate CI artifacts, PKG, Git, or installed software.
An upstream version upgrade is never automatically approved merely because the
lock and staged hashes match.

## Scope boundaries

- The model is not tracked in Git. `stage_model.zsh` and
  `verify_release_package.zsh` check it against the locked hash.
- The dual-liveness patch is for llama-server, which macOS does not ship (the
  macOS scorer runs llama.cpp in its own process).
- macOS generated executables/PKGs are not tracked in this lock;
  `verify_release_package.zsh` audits each package.
