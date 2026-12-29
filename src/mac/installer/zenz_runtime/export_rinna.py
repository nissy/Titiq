# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Reproduce the pinned Q8_0 GGUF from the original rinna checkpoint."""

import hashlib
from pathlib import Path
import sys
import tempfile
import urllib.request

import gguf
import numpy as np
from safetensors import safe_open
import sentencepiece as sp

REVISION = '8e91527b3276e0565154935e84a08bf0137ed99f'
URL = f'https://huggingface.co/rinna/japanese-gpt2-xsmall/resolve/{REVISION}'
FILES = {
    'model.safetensors': '06662948dfa3227e3a42200787f28e86657d0f1e37a4ba1439452419581a4229',
    'spiece.model': 'b5cbdfa8aa7c54c8c5af85b78c309c54a5f2749a20468bf6f60eee007fe6fec1',
}


def export(source, destination):
    writer = gguf.GGUFWriter(destination, 'gpt2')
    writer.add_type('model')
    writer.add_name('Japanese Gpt2 Xsmall')
    writer.add_organization('Rinna')
    writer.add_size_label('37M')
    # Architecture from config.json at REVISION. The inner size is not 4*d.
    writer.add_block_count(6)
    writer.add_context_length(1024)
    writer.add_embedding_length(512)
    writer.add_feed_forward_length(2304)
    writer.add_head_count(8)
    writer.add_layer_norm_eps(1e-5)
    vocab = sp.SentencePieceProcessor(model_file=str(source / 'spiece.model'))
    ids = range(vocab.get_piece_size())
    writer.add_tokenizer_model('t5')  # Unigram, not GPT-2 byte BPE.
    writer.add_token_list([vocab.id_to_piece(i) for i in ids])
    writer.add_token_scores([vocab.get_score(i) for i in ids])
    writer.add_token_types([2 if vocab.is_unknown(i) else
                            3 if vocab.is_control(i) else 1 for i in ids])
    writer.add_unk_token_id(0)
    writer.add_bos_token_id(1)
    writer.add_eos_token_id(2)
    writer.add_add_bos_token(False)
    writer.add_add_eos_token(False)
    writer.add_add_space_prefix(True)
    writer.add_quantization_version(2)
    writer.add_file_type(7)

    names = gguf.get_tensor_name_map(gguf.MODEL_ARCH.GPT2, 6)
    with safe_open(source / 'model.safetensors', framework='np') as weights:
        tensors = {}
        for key in weights.keys():
            if key.endswith(('.attn.bias', '.attn.masked_bias')):
                continue  # constant attention masks
            name = names.get_name(key, try_suffixes=('.weight', '.bias'))
            if not name or name in tensors:
                raise ValueError(key)
            tensors[name] = key
        for name in sorted(tensors, key=lambda s: (s.startswith('blk.'), s)):
            data = weights.get_tensor(tensors[name])
            kind = gguf.GGMLQuantizationType.F32
            if data.ndim == 2 and name != 'position_embd.weight':
                if name.startswith('blk.'):
                    data = data.T  # Hugging Face Conv1D layout
                # Match the FP16 intermediate used by llama-quantize.
                data = np.ascontiguousarray(data, dtype=np.float16).astype(np.float32)
                kind = gguf.GGMLQuantizationType.Q8_0
                data = gguf.quantize(data, kind)
            writer.add_tensor(name, data, raw_dtype=kind)
    writer.write_header_to_file()
    writer.write_kv_data_to_file()
    writer.write_tensors_to_file()
    writer.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        for filename, expected in FILES.items():
            path = directory / filename
            urllib.request.urlretrieve(f'{URL}/{filename}', path)
            with path.open('rb') as stream:
                if hashlib.file_digest(stream, 'sha256').hexdigest() != expected:
                    raise ValueError(f'Unexpected rinna file: {filename}')
        export(directory, sys.argv[1])
