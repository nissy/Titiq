#ifndef MOZC_ZENZ_ZENZ_WIRE_PROTOCOL_H_
#define MOZC_ZENZ_ZENZ_WIRE_PROTOCOL_H_

#include <cstdint>
#include <string_view>
#include <type_traits>

namespace mozc {
namespace zenz {

// Local scorer protocol shared by the Mozc client and titiq_zenz_scorer.
//
// The protocol is intentionally a packed, native-endian structure because both
// endpoints are local processes built for the same platform and architecture.
// Keep the constants and field layout stable unless both endpoints are updated
// together with a protocol version change.
inline constexpr uint32_t kZenzWireMagic = 0x315A4E5A;  // "ZNZ1"
inline constexpr uint16_t kZenzWireVersion = 1;
// A request of this version also asks for the generated tokens' candidates
// with their probabilities (zenz/zenz_token_info.h). Its request header is
// the same as version 1. Its response header is followed by a
// ZenzWireTokenInfoHeader, then the value, the debug text and the token
// information. A scorer answers in the version it was asked in, so a client
// and a scorer of different builds still talk version 1; a scorer that does
// not know version 2 answers it with a version 1 error.
inline constexpr uint16_t kZenzWireVersionTokenInfo = 2;
inline constexpr uint32_t kZenzWireMaxTokenInfoBytes = 256 * 1024;
// A request of this version asks the scorer to check a sentence instead of
// generating one: its request header is followed by a ZenzWireVerifyHeader,
// then the prompt and the sentence. The response has version 2's layout; its
// value is empty and its token information describes every token of the
// sentence (the sentence's own token, with the model's most likely tokens at
// that position), then one entry with empty bytes for the position after the
// sentence, whose logprob is that of the end of text. An empty sentence asks
// only for that last entry. Only a scorer that runs
// the model in its own process answers it; others answer with an error.
//
// An answer's figures travel in its debug text, never the user's text, as
// space-separated name=value pairs after a word naming the request
// ("verify ..." or "generate ..."). A client ignores the names it does not
// know, so figures are added without a version change. Among them:
// context_steps_dropped and conditions_dropped, how much of the prompt gave
// way to fit the model's window (steps of the text before the reading, and
// conditions left out whole: settings, style, profile, topic in that order).
inline constexpr uint16_t kZenzWireVersionVerify = 3;
// A v3 check generates no text. Reserve this max_output_chars value
// to request a stable prefix on the first check. Older scorers clamp
// this unused generation limit and return the same v3 response format.
inline constexpr uint32_t kZenzVerifyStablePrefix = UINT32_MAX;
// On an opted-in first check, prepare the optional CPU model even if
// the earlier composition hint was superseded. Stable prefix implies this.
inline constexpr uint32_t kZenzVerifyPreload = UINT32_MAX - 1;
// Load the model without requesting the initial Space CPU batch width.
inline constexpr uint32_t kZenzVerifyLivePreload = UINT32_MAX - 2;
// v3/v4/v5 generate no text. Only continuations may echo the scorer's
// branch_id in this reserved range of the otherwise unused limit.
inline constexpr uint32_t kFirstZenzBranchId = uint32_t{1} << 31;
inline constexpr bool IsZenzBranchId(uint32_t value) {
  return value >= kFirstZenzBranchId && value < kZenzVerifyLivePreload;
}
// NumberUtil's ordinary and formal numerals, including both spellings of
// zero. ASCII digits are compared after folding full-width characters.
inline constexpr std::u32string_view kReviewNumberChars =
    U"0123456789〇零一二三四五六七八九十百千万億兆京壱弐参拾阡萬";

// Optional batch review, advertised by " rinna=1" on a successful v3
// response. Same headers as v3. The target starts with A
// (two sentences only, the client verified a positive Zenz lead), B
// (both models must agree), C (combined scores), D (retained word before
// an unchanged quantity, pair only), E followed by three digits 1..9
// (first strict index, first joint revision, corresponding single edit),
// F (dictionary-checked compound stem, pair only), G (baseline, original,
// two-word alternative), or a digit 2..9 (first
// index requiring both, earlier entries combined), then a NUL-separated list of
// nonempty sentences (baseline first). Response value: one zero-based
// index byte, no token information. Never ask an old scorer for v4.
inline constexpr uint16_t kZenzWireVersionRerank = 4;
// A v3 Space check advertising " batch_verify=1" allows continuations
// on its branch to send two nonempty sentences separated by a single NUL.
// Same headers and combined target limit as v3. Only the first sentence
// is answered. The second is a speculative check, never a replacement.
inline constexpr uint16_t kZenzWireVersionBatchVerify = 5;
// Initial verification only. The NUL-separated target starts with the
// ordinary verification target. The ordinary token response also carries
// one index byte (zero keeps the original). An optional nonzero second
// byte marks lower-scoring baselines by position for conflicts with later
// corrections. Probe before sending choices.
inline constexpr uint16_t kZenzWireVersionHomophones = 6;
inline constexpr uint32_t kMaxHomophones = 8;
inline constexpr uint32_t kMaxRerankChoices = 16;
inline constexpr uint32_t kZenzWireMaxVerifyTargetBytes = 4096;
inline constexpr uint16_t kZenzWireKindRequest = 1;
inline constexpr uint16_t kZenzWireKindResponse = 2;
// Preparation request, acknowledged by an empty response. Only the magic,
// version and kind fields are set. No request body, model path, generation or
// input text.
inline constexpr uint16_t kZenzWireKindPrepareRerank = 3;

// Empty v1 request. A supporting peer returns the version in one value
// byte. No text, generation, or model state is involved in this exchange.
inline constexpr uint16_t kZenzWireKindProbeHomophones = 4;

inline constexpr uint32_t kZenzWireStatusOk = 0;
inline constexpr uint32_t kZenzWireStatusError = 1;
inline constexpr uint32_t kZenzWireStatusTimeout = 2;

#pragma pack(push, 1)
struct ZenzWireRequestHeader {
  uint32_t magic;
  uint16_t version;
  uint16_t kind;
  uint32_t generation;
  uint32_t timeout_msec;
  uint32_t max_output_chars;
  uint32_t prompt_size;
};

struct ZenzWireResponseHeader {
  uint32_t magic;
  uint16_t version;
  uint16_t kind;
  uint32_t generation;
  uint32_t status;
  uint32_t latency_msec;
  uint32_t value_size;
  uint32_t debug_size;
};

struct ZenzWireTokenInfoHeader {
  uint32_t token_info_size;
};

struct ZenzWireVerifyHeader {
  uint32_t target_size;
};
#pragma pack(pop)

static_assert(sizeof(ZenzWireRequestHeader) == 24);
static_assert(sizeof(ZenzWireResponseHeader) == 28);
static_assert(sizeof(ZenzWireTokenInfoHeader) == 4);
static_assert(sizeof(ZenzWireVerifyHeader) == 4);
static_assert(std::is_trivially_copyable_v<ZenzWireRequestHeader>);
static_assert(std::is_trivially_copyable_v<ZenzWireResponseHeader>);
static_assert(std::is_standard_layout_v<ZenzWireRequestHeader>);
static_assert(std::is_standard_layout_v<ZenzWireResponseHeader>);

}  // namespace zenz
}  // namespace mozc

#endif  // MOZC_ZENZ_ZENZ_WIRE_PROTOCOL_H_
