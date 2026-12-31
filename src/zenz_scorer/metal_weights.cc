// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

#include "zenz_scorer/metal_weights.h"

#include <dispatch/dispatch.h>
#include <sys/mman.h>

#include <algorithm>
#include <array>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string_view>

#include "llama.h"

namespace mozc::zenz_scorer::internal {
void UnmapWeights::operator()(uint8_t* data) const { munmap(data, size); }

namespace {

// Bound both temporary images and the work of rewriting tensor offsets.
// The small model has 149 tensors, 71 MiB on disk, 184 MiB fully expanded.
constexpr size_t kInputLimit = 96 << 20;
constexpr size_t kImageLimit = 224 << 20;
using File = std::unique_ptr<FILE, decltype(&fclose)>;
using Metadata = std::unique_ptr<gguf_context, decltype(&gguf_free)>;

// Anonymous pages are released immediately at each stage, without keeping
// two large temporary buffers in the allocator after startup.
WeightImage AllocateImage(size_t size) {
  void* data = mmap(nullptr, size, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANON, -1, 0);
  if (data == MAP_FAILED) return {};
  return WeightImage(static_cast<uint8_t*>(data), UnmapWeights{size});
}

WeightImage ReadWeights(const std::string& path) {
  File file(fopen(path.c_str(), "rb"), fclose);
  if (!file || fseek(file.get(), 0, SEEK_END)) return {};
  const long size = ftell(file.get());
  if (size <= 0 || static_cast<size_t>(size) > kInputLimit ||
      fseek(file.get(), 0, SEEK_SET))
    return {};
  auto bytes = AllocateImage(size);
  if (!bytes ||
      fread(bytes.get(), 1, size, file.get()) != static_cast<size_t>(size))
    return {};
  return bytes;
}

// The bundled model only looks up rows of the input embedding. Expanding
// the large down projections also buys little speed for the memory cost.
bool ShouldExpandWeight(std::string_view name) {
  return name != "token_embd.weight" && !name.ends_with(".ffn_down.weight");
}

// The two K formats use blocks of 256 elements. Split only at complete
// blocks. Each worker owns its scratch array and a disjoint slice of output.
void ExpandBlocks(ggml_type type, const uint8_t* src, size_t bytes,
                  ggml_fp16_t* dst) {
  const auto& traits = *ggml_get_type_traits(type);
  const size_t blocks = bytes / traits.type_size;
  constexpr size_t kChunk = 16;
  auto expand = [&](size_t part) {
    std::array<float, kChunk * 256> scratch;
    const size_t end = blocks * (part + 1) / 4;
    for (size_t b = blocks * part / 4; b < end; b += kChunk) {
      const size_t count = std::min(kChunk, end - b) * traits.blck_size;
      traits.to_float(src + b * traits.type_size, scratch.data(), count);
      ggml_fp32_to_fp16_row(scratch.data(), dst + b * traits.blck_size, count);
    }
  };
  dispatch_apply_f(4, DISPATCH_APPLY_AUTO, &expand, [](void* p, size_t part) {
    (*static_cast<decltype(expand)*>(p))(part);
  });
}

}  // namespace

WeightImage ExpandMetalWeights(std::span<const uint8_t> source) {
  if (source.empty() || source.size() > kInputLimit ||
      reinterpret_cast<uintptr_t>(source.data()) % alignof(float) != 0)
    return {};
  const auto parse = [&] {
    return Metadata(
        gguf_init_from_buffer(source.data(), source.size(), {true, nullptr}),
        gguf_free);
  };
  const auto input = parse();
  if (!input) return {};
  const int64_t n = gguf_get_n_tensors(input.get());
  const size_t alignment = gguf_get_alignment(input.get());
  const size_t data = gguf_get_data_offset(input.get());
  if (n <= 0 || n > 256 || alignment != GGUF_DEFAULT_ALIGNMENT ||
      data > source.size())
    return {};
  // gguf_set_tensor_type also updates every subsequent offset. Keep the
  // source directory intact until the last tensor has been read.
  const auto output = parse();
  if (!output) return {};
  bool changed = false;
  for (int64_t i = 0; i < n; ++i) {
    const auto type = gguf_get_tensor_type(input.get(), i);
    const size_t offset = gguf_get_tensor_offset(input.get(), i);
    const size_t bytes = gguf_get_tensor_size(input.get(), i);
    const char* name = gguf_get_tensor_name(input.get(), i);
    if (!*name || gguf_find_tensor(input.get(), name) != i || !bytes ||
        offset > source.size() - data || bytes > source.size() - data - offset)
      return {};
    if (type == GGML_TYPE_F32 || type == GGML_TYPE_F16) continue;
    if (type != GGML_TYPE_Q5_K && type != GGML_TYPE_Q6_K) return {};
    const auto& traits = *ggml_get_type_traits(type);
    if (!traits.to_float || traits.blck_size != 256 ||
        bytes % traits.type_size != 0)
      return {};
    if (!ShouldExpandWeight(name)) continue;
    gguf_set_tensor_type(output.get(), name, GGML_TYPE_F16);
    changed = true;
  }
  if (!changed) return {};
  const size_t header = gguf_get_meta_size(output.get());
  if (header > kImageLimit) return {};
  size_t size = header;
  for (int64_t i = 0; i < n; ++i) {
    const size_t bytes = gguf_get_tensor_size(output.get(), i);
    if (gguf_get_tensor_offset(output.get(), i) != size - header ||
        bytes > kImageLimit - size)
      return {};
    size += (bytes + alignment - 1) / alignment * alignment;
  }
  auto image = AllocateImage(size);
  if (!image) return {};
  gguf_get_meta_data(output.get(), image.get());
  for (int64_t i = 0; i < n; ++i) {
    const auto type = gguf_get_tensor_type(input.get(), i);
    const size_t bytes = gguf_get_tensor_size(input.get(), i);
    const uint8_t* src =
        source.data() + data + gguf_get_tensor_offset(input.get(), i);
    uint8_t* dst =
        image.get() + header + gguf_get_tensor_offset(output.get(), i);
    if (!ggml_validate_row_data(type, src, bytes)) return {};
    if (type == gguf_get_tensor_type(output.get(), i)) {
      std::memcpy(dst, src, bytes);
    } else {
      ExpandBlocks(type, src, bytes, reinterpret_cast<ggml_fp16_t*>(dst));
      if (!ggml_validate_row_data(GGML_TYPE_F16, dst,
                                  gguf_get_tensor_size(output.get(), i)))
        return {};
    }
  }
  return image;
}

llama_model* LoadMetalWeights(const std::string& path,
                              llama_model_params params) {
  try {
    // Release the source before allocating Metal buffers. Use the regular
    // GGUF file loader for required tensors, dimensions and tied output.
    auto source = ReadWeights(path);
    if (!source) return nullptr;
    auto image = ExpandMetalWeights({source.get(), source.get_deleter().size});
    source.reset();
    if (!image) return nullptr;
    File file(fmemopen(image.get(), image.get_deleter().size, "rb"), fclose);
    if (!file) return nullptr;
    // This stream has no file descriptor. Copy all tensors before returning.
    params.load_mode = LLAMA_LOAD_MODE_NONE;
    return llama_model_load_from_file_ptr(file.get(), params);
  } catch (...) {
    return nullptr;
  }
}

}  // namespace mozc::zenz_scorer::internal
