// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
#ifndef MOZC_CLIENT_PREPARED_REPLY_VALIDATION_H_
#define MOZC_CLIENT_PREPARED_REPLY_VALIDATION_H_

#include <cstddef>
#include "base/util.h"
#include "protocol/commands.pb.h"

namespace mozc::client {
// Pure request/effect shape checks. Not a transport, host decision, or authority.
inline bool PlainKey(const commands::KeyEvent& key, const commands::Context& context) {
  if (context.input_field_type() != commands::Context::NORMAL ||
      context.is_private_input() || context.has_preceding_text() ||
      context.has_following_text() || context.has_zenz_preceding_text() ||
      !context.unknown_fields().empty() || context.experimental_features_size() != 0 ||
      !key.unknown_fields().empty() || key.has_modifiers() || key.modifier_keys_size() != 0 ||
      key.probable_key_event_size() != 0 || key.has_key_string() || key.has_activated() ||
      key.input_style() != commands::KeyEvent::FOLLOW_MODE ||
      (key.has_mode() && key.mode() != commands::HIRAGANA)) {
    return false;
  }
  return (key.special_key() == commands::KeyEvent::ENTER && !key.has_key_code()) ||
         (key.special_key() == commands::KeyEvent::NO_SPECIALKEY &&
          key.has_key_code() && key.key_code() >= 'a' && key.key_code() <= 'z');
}

inline bool HasUnsupportedEffect(const commands::Output& out) {
  return !out.unknown_fields().empty() || out.has_url() || out.has_config() || out.has_config_update_result() ||
         out.has_callback() || out.has_launch_tool_mode() || out.has_deletion_range() ||
         out.has_candidate_window() || out.all_candidate_words().candidates_size() > 0 ||
         out.incognito_candidate_words().candidates_size() > 0 ||
         out.has_key() || out.has_engine_reload_response() || out.has_dictionary_cost_lookup_result() ||
         out.has_command_sequence_resume_generation() || out.replay_key_after_commit() ||
         out.zenz_live_correction_pending() || out.zenz_preceding_text_request_length() != 0 ||
         out.live_conversion_pending() || out.pre_live_conversion_reading() || out.live_conversion() ||
         (out.has_mode() && out.mode() != commands::HIRAGANA) ||
         (out.status().has_activated() && !out.status().activated()) ||
         (out.status().has_mode() && out.status().mode() != commands::HIRAGANA);
}

inline bool MatchesPreparedHiraganaOpenReply(const commands::Output& out) {
  return out.has_consumed() && out.consumed() &&
         out.status().has_activated() && out.status().activated() &&
         out.status().has_mode() && out.status().mode() == commands::HIRAGANA &&
         !HasUnsupportedEffect(out) && !out.has_result() && !out.has_preedit();
}

inline bool MatchesPlainReply(const commands::KeyEvent& key, const commands::Output& out) {
  if (!out.has_consumed() || HasUnsupportedEffect(out)) return false;
  if (!out.consumed()) return !out.has_result() && !out.has_preedit();
  if (key.special_key() == commands::KeyEvent::ENTER) {
    return !out.has_preedit() && out.has_result() && out.result().type() == commands::Result::STRING &&
           out.result().unknown_fields().empty() && out.result().cursor_offset() == 0 && !out.result().value().empty() &&
           Util::IsValidUtf8(out.result().value());
  }
  if (out.has_result() || !out.has_preedit() || !out.preedit().unknown_fields().empty() ||
      out.preedit().segment_size() == 0) return false;
  size_t scalar_count = 0;
  for (const auto& segment : out.preedit().segment()) {
    if (!segment.unknown_fields().empty() || segment.value().empty() || !Util::IsValidUtf8(segment.value()) ||
        Util::CharsLen(segment.value()) != segment.value_length()) return false;
    scalar_count += segment.value_length();
  }
  return out.preedit().cursor() <= scalar_count;
}

}  // namespace mozc::client
#endif  // MOZC_CLIENT_PREPARED_REPLY_VALIDATION_H_
