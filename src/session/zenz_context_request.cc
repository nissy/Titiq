// Copyright 2026
// Licensed under the same terms as Mozc.

#include "session/zenz_context_request.h"

#include <algorithm>
#include <cstdint>

namespace mozc {
namespace session {
namespace {

// Platform acquisition is intentionally bounded even though the historical
// Session-side left-context setting has no equivalent clamp.
constexpr uint32_t kMaxAcquisitionLength = 128;

}  // namespace

uint32_t GetZenzPrecedingTextRequestLength(
    const config::Config& config,
    const commands::Context::InputFieldType input_field_type,
    const bool may_snapshot_client_context) {
  if (!may_snapshot_client_context || !config.use_live_conversion() ||
      !config.use_zenz_live_correction() ||
      input_field_type == commands::Context::PASSWORD) {
    return 0;
  }
  return std::min(config.zenz_live_correction_left_context_length(),
                  kMaxAcquisitionLength);
}

void AttachZenzPrecedingTextRequest(const uint32_t length,
                                    commands::Output* output) {
  if (output == nullptr) {
    return;
  }
  output->clear_zenz_preceding_text_request_length();
  if (length > 0) {
    output->set_zenz_preceding_text_request_length(length);
  }
}

}  // namespace session
}  // namespace mozc
