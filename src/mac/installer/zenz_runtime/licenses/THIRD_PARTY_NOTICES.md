# Third-party notices

This product includes third-party software and model files.

## Zenz v3.2 small GGUF

- Repository: Miwa-Keita/zenz-v3.2-small-gguf
- Source: Hugging Face
- Original model file: ggml-model-Q5_K_M.gguf
- Included file: models/zenz-v3.2-small-Q5_K_M.gguf
- Author: Keita Miwa (Miwa-Keita)
- License: Creative Commons Attribution-ShareAlike 4.0 International (CC BY-SA 4.0), https://creativecommons.org/licenses/by-sa/4.0/
- License history: the model card stated the Apache License 2.0 when the file was uploaded (commit c67e03e, 2026-05-06) and CC BY-SA 4.0 since 2026-11-07 (commit ef3e66e). Titiq follows the current license.
- Source repository URL: https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf
- Source file URL: https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf/blob/main/ggml-model-Q5_K_M.gguf
- Source commit observed for the model upload: c67e03e
- Changes: none. Distributed without modification except for file placement, file naming, and packaging into the macOS PKG installer.

## llama.cpp / ggml runtime

- Project: ggml-org/llama.cpp
- Source repository URL: https://github.com/ggml-org/llama.cpp
- Source tag: v0.7.0
- Source commit: 620d2225cc436ab0b001e3200e590e3b286ef9ab
- Included in: titiq_zenz_scorer (macOS Universal, arm64 and x86_64), statically linked
- Modifications: the Titiq tokenizer compatibility patch (patches/llama-vocab-gpt2-small-japanese-char.patch)
- License: MIT License
- Notes: Runs the bundled Zenz GGUF model inside the scorer process.

## Privacy note

Zenz live correction is designed to run locally. The scorer runs the model in its own process and is reached only through a private per-user Unix-domain socket; it opens no network socket. User input is not intentionally sent to external servers by this feature.

Left context is sanitized before being included in prompts; sensitive-looking context such as URLs, email addresses, file paths, tokens, and long numeric identifiers is rejected before prompt construction.

## rinna Japanese GPT-2 xsmall

- Source: https://huggingface.co/rinna/japanese-gpt2-xsmall/tree/8e91527b3276e0565154935e84a08bf0137ed99f
- Publisher: rinna Co., Ltd.
- License: MIT (see rinna-MIT.txt). The model card specifies MIT without a separate copyright line. The publisher is credited here by Titiq.
- Changes: converted the weights and SentencePiece vocabulary to GGUF, quantized via FP16 to Q8_0. No fine-tuning.
- Included file: models/rinna-japanese-gpt2-xsmall-Q8_0.gguf
- Used locally for a second comparison of ordinary Space conversion candidates.
