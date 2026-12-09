#include "zenz/zenz_token_info.h"

#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace mozc {
namespace zenz {
namespace {

// Both ends are local processes built together for one platform, as in
// zenz_wire_protocol.h: the float is copied in native byte order.
constexpr uint8_t kEncodingVersion = 1;

bool IsValidLogprob(float logprob) {
  return std::isfinite(logprob) && logprob <= 0.0f;
}

void AppendEntry(std::string_view bytes, float logprob, std::string* out) {
  out->push_back(static_cast<char>(bytes.size()));
  out->append(bytes);
  char raw[sizeof(float)];
  std::memcpy(raw, &logprob, sizeof(float));
  out->append(raw, sizeof(float));
}

class Reader {
 public:
  explicit Reader(std::string_view data) : data_(data) {}

  bool ReadByte(uint8_t* value) {
    if (position_ >= data_.size()) {
      return false;
    }
    *value = static_cast<uint8_t>(data_[position_++]);
    return true;
  }

  bool ReadEntry(std::string* bytes, float* logprob) {
    uint8_t size = 0;
    if (!ReadByte(&size) || data_.size() - position_ < size + sizeof(float)) {
      return false;
    }
    bytes->assign(data_.substr(position_, size));
    position_ += size;
    std::memcpy(logprob, data_.data() + position_, sizeof(float));
    position_ += sizeof(float);
    return IsValidLogprob(*logprob);
  }

  bool AtEnd() const { return position_ == data_.size(); }

 private:
  std::string_view data_;
  size_t position_ = 0;
};

}  // namespace

std::string EncodeZenzTokenInfo(const std::vector<ZenzTokenInfo>& tokens) {
  if (tokens.empty() || tokens.size() > kMaxZenzTokenInfoTokens) {
    return "";
  }
  std::string out;
  out.push_back(static_cast<char>(kEncodingVersion));
  out.push_back(static_cast<char>(tokens.size() & 0xFF));
  out.push_back(static_cast<char>(tokens.size() >> 8));
  for (const ZenzTokenInfo& token : tokens) {
    if (token.bytes.size() > kMaxZenzTokenInfoBytes ||
        !IsValidLogprob(token.logprob) ||
        token.top.size() > kMaxZenzTokenInfoAlternatives) {
      return "";
    }
    AppendEntry(token.bytes, token.logprob, &out);
    out.push_back(static_cast<char>(token.top.size()));
    for (const ZenzTokenAlternative& alternative : token.top) {
      if (alternative.bytes.size() > kMaxZenzTokenInfoBytes ||
          !IsValidLogprob(alternative.logprob)) {
        return "";
      }
      AppendEntry(alternative.bytes, alternative.logprob, &out);
    }
  }
  return out;
}

bool DecodeZenzTokenInfo(std::string_view encoded,
                         std::vector<ZenzTokenInfo>* tokens) {
  tokens->clear();
  Reader reader(encoded);
  uint8_t version = 0, low = 0, high = 0;
  if (!reader.ReadByte(&version) || version != kEncodingVersion ||
      !reader.ReadByte(&low) || !reader.ReadByte(&high)) {
    return false;
  }
  const size_t count = static_cast<size_t>(low) | (static_cast<size_t>(high) << 8);
  if (count == 0 || count > kMaxZenzTokenInfoTokens) {
    return false;
  }
  std::vector<ZenzTokenInfo> decoded(count);
  for (ZenzTokenInfo& token : decoded) {
    uint8_t alternatives = 0;
    if (!reader.ReadEntry(&token.bytes, &token.logprob) ||
        !reader.ReadByte(&alternatives) ||
        alternatives > kMaxZenzTokenInfoAlternatives) {
      return false;
    }
    token.top.resize(alternatives);
    for (ZenzTokenAlternative& alternative : token.top) {
      if (!reader.ReadEntry(&alternative.bytes, &alternative.logprob)) {
        return false;
      }
    }
  }
  if (!reader.AtEnd()) {
    return false;
  }
  *tokens = std::move(decoded);
  return true;
}

}  // namespace zenz
}  // namespace mozc
