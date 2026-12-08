// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
#include "session/zenz_continuation_predictor.h"

#include <optional>
#include <string>
#include <utility>

#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "base/util.h"

namespace mozc {
namespace session {
namespace {

// U+EE02: what follows is the text before the reading. With nothing after
// it, Zenz goes on writing that text.
constexpr absl::string_view kContextMarker = "\xEE\xB8\x82";
// Zenz reads this much of the text before the continuation.
constexpr size_t kMaxPromptChars = 48;
// A longer answer is cut off by the scorer and dropped: it is not an
// everyday phrase, and often a loop.
constexpr uint32_t kMaxContinuationChars = 24;
constexpr size_t kMinContinuationChars = 2;

bool EndsSentence(char32_t c) {
  return c == U'。' || c == U'！' || c == U'？' || c == U'!' || c == U'?';
}

bool IsOfferable(char32_t c) {
  if (c < 0x20 || c == 0x7f) return false;
  if (c >= 0xE000 && c <= 0xF8FF) return false;  // private use: Zenz markers
  if (c >= 0xFE00 && c <= 0xFE0F) return false;  // variation selectors
  if (c == 0x200B || c == 0x200D || c == 0xFFFD) return false;
  return c < 0x1F000;  // no emoji
}

std::u32string LastChars(absl::string_view text, size_t count) {
  std::u32string chars = Util::Utf8ToUtf32(text);
  if (chars.size() > count) chars.erase(0, chars.size() - count);
  return chars;
}

}  // namespace

namespace {
// Keeps these apart from the corrections in the same store, whose context
// classes describe the text before the reading.
constexpr absl::string_view kFeedbackClass = "continuation";
}  // namespace

std::string ChooseZenzContinuation(const ZenzFeedbackStore& store, absl::string_view text,
                                   absl::string_view predicted, bool personal) {
  if (!personal) return std::string(predicted);
  for (const ZenzFeedbackCandidate& taken : store.GetAcceptedCandidates(text, kFeedbackClass)) {
    // The file can be edited and imported: what it holds is offered only if
    // it could have been offered in the first place.
    if (!taken.hard_rejected && TrimZenzContinuation(taken.value) == taken.value) {
      return taken.value;
    }
  }
  if (predicted.empty() || store.IsManuallyBlocked(text, kFeedbackClass, predicted)) return "";
  return std::string(predicted);
}

void RecordZenzContinuationFeedback(ZenzFeedbackStore* store, absl::string_view text,
                                    absl::string_view continuation, bool accepted) {
  if (text.empty() || continuation.empty()) return;
  if (accepted) {
    store->RecordAccepted(text, kFeedbackClass, continuation);
  } else if (store->Decide(text, kFeedbackClass, continuation).rejected_count == 0) {
    // Once may be a slip of the finger.
    store->RecordRejected(text, kFeedbackClass, continuation, "continuation_declined");
  } else {
    (void)store->RecordManualBlock(text, kFeedbackClass, continuation);
  }
}

std::string TrimZenzContinuation(absl::string_view generated) {
  std::u32string kept;
  for (const char32_t c : Util::Utf8ToUtf32(generated)) {
    if (!IsOfferable(c)) return "";
    kept.push_back(c);
    if (EndsSentence(c)) break;
  }
  // Only what finishes the sentence is offered. What stops midway was, when
  // tried, a guess about what the writer means to say next, and mostly wrong.
  if (kept.size() < kMinContinuationChars || !EndsSentence(kept.back()) ||
      kept.front() == U'、' || EndsSentence(kept.front())) {
    return "";
  }
  return Util::Utf32ToUtf8(kept);
}

ZenzContinuationPredictor::ZenzContinuationPredictor(std::unique_ptr<ZenzClient> client)
    : worker_(std::move(client)) {}

void ZenzContinuationPredictor::Request(absl::string_view left_context, absl::string_view text,
                                        absl::string_view pipe_name, uint32_t timeout_msec) {
  if (text == text_) return;
  const std::u32string before = LastChars(absl::StrCat(left_context, text), kMaxPromptChars);
  // A finished sentence has no continuation to offer.
  if (text.empty() || before.empty() || EndsSentence(before.back())) {
    Cancel();
    return;
  }
  text_ = std::string(text);
  ZenzLiveRequest request;
  request.generation = ++generation_;
  request.key = text_;
  request.prompt = absl::StrCat(kContextMarker, Util::Utf32ToUtf8(before));
  request.pipe_name = std::string(pipe_name);
  request.timeout_msec = timeout_msec;
  request.max_output_chars = kMaxContinuationChars;
  worker_.Submit(std::move(request));
}

std::string ZenzContinuationPredictor::Take(absl::string_view text) {
  std::string continuation;
  if (!text_.empty() && text == text_) {
    const std::optional<ZenzLiveResponse> response = worker_.TakeResult(generation_);
    if (response.has_value() && response->ok) {
      continuation = TrimZenzContinuation(response->value);
    }
  }
  Cancel();
  return continuation;
}

void ZenzContinuationPredictor::Cancel() {
  if (text_.empty()) return;
  text_.clear();
  worker_.CancelPending();
}

}  // namespace session
}  // namespace mozc
