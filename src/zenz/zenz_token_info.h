#ifndef MOZC_ZENZ_ZENZ_TOKEN_INFO_H_
#define MOZC_ZENZ_ZENZ_TOKEN_INFO_H_

#include <cstddef>
#include <string>
#include <string_view>
#include <vector>

namespace mozc {
namespace zenz {

// One token the model could have generated at a position, with its natural
// log probability before sampling.  `bytes` is the token's raw text; a token
// may hold part of a UTF-8 character.  An empty `bytes` is the end of text.
struct ZenzTokenAlternative {
  std::string bytes;
  float logprob = 0.0f;
};

// One generated token: the token the model chose and the most likely tokens
// at the same position (the chosen one among them).
struct ZenzTokenInfo {
  std::string bytes;
  float logprob = 0.0f;
  std::vector<ZenzTokenAlternative> top;
};

// Bounds of the encoded token information.  Longer outputs are not described
// rather than described in part.
inline constexpr size_t kMaxZenzTokenInfoTokens = 256;
inline constexpr size_t kMaxZenzTokenInfoAlternatives = 16;
inline constexpr size_t kMaxZenzTokenInfoBytes = 255;

// Encodes the tokens for the scorer's response.  Returns an empty string when
// `tokens` is empty or exceeds the bounds above.
std::string EncodeZenzTokenInfo(const std::vector<ZenzTokenInfo>& tokens);

// Decodes what EncodeZenzTokenInfo() produced.  Returns false, leaving
// `tokens` empty, for anything else.
bool DecodeZenzTokenInfo(std::string_view encoded,
                         std::vector<ZenzTokenInfo>* tokens);

}  // namespace zenz
}  // namespace mozc

#endif  // MOZC_ZENZ_ZENZ_TOKEN_INFO_H_
