// Copyright 2010-2021, Google Inc.
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//     * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//     * Neither the name of Google Inc. nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "session/zenz_proper_noun_protection.h"

#include <string>
#include <utility>
#include <vector>

#include "absl/strings/string_view.h"

namespace mozc::session {

bool ShouldProtectSystemProperNounReadings(
    const std::vector<std::string>& token_readings) {
  if (token_readings.empty()) {
    return false;
  }

  // Minimal high-risk seed list: these are deliberately not permanent
  // bans on Zenz conversion, only exemptions from the new system-name guard.
  // Entries are full lexical readings (not substrings of the full sentence).
  // Curated whole-reading exceptions: common non-name meanings can otherwise
  // become impossible to recover when Mozc selected a proper-name node.
  // The list is intentionally NOT all homophones of proper nouns.  In
  // particular, けん/県 and しょうじ/商事 are intentionally excluded to retain
  // protection of compounds such as 奈良県 and 佐藤商事 under the current
  // all-token exception policy. Review each addition against compound tests.
  constexpr absl::string_view kAmbiguousReadings[] = {
      "あい", "あおい", "あかね", "あかり", "あき", "あきた",
      "あさひ", "あや", "あゆみ", "あゆむ", "あらい", "あんな",
      "いこう", "いずみ", "えり", "おか", "かい", "かいとう",
      "かおり", "かおる", "かける", "かこう", "かすみ", "かとう",
      "かな", "かんじ", "かんせい", "かんだ", "きかん", "きし",
      "きせい", "きた", "きょう", "ぎふ", "くるみ", "けんじ",
      "こう", "こうえい", "こうかん", "こうし", "こうしょう", "こうじ",
      "こうせい", "こうち", "さくら", "さつき", "さとう", "さとる",
      "しおり", "しげる", "しこう", "しずか", "しのぶ", "しみず",
      "しょう", "しょうこ", "しんこう", "しんじ", "じゅん", "すすむ",
      "すずき", "すみれ", "せいか", "せいかく", "せいじ", "せんだい",
      "そら", "たくみ", "たける", "とうこう", "とおる", "なお",
      "なつ", "なみ", "なら", "のぞみ", "のぼる", "はじめ",
      "はな", "はら", "はる", "はるか", "ひかり", "ひかる",
      "ひとみ", "ひなた", "ふじ", "まい", "まこと", "まさる",
      "まもる", "みえ", "みき", "みさき", "みどり", "みなと",
      "みなみ", "みらい", "めい", "めぐみ", "もり", "ゆうき",
      "ゆかり", "ゆき", "ゆめ", "ゆり", "りく", "りょう",
      "れい", "れん", "わたる",
  };
  for (const std::string& reading : token_readings) {
    bool is_exception = false;
    for (absl::string_view exception : kAmbiguousReadings) {
      if (absl::string_view(reading) == exception) {
        is_exception = true;
        break;
      }
    }
    if (!is_exception) {
      return true;
    }
  }
  return false;
}

bool ShouldProtectSelectedSystemProperNoun(
    absl::string_view reading, absl::string_view surface,
    const std::vector<std::string>& token_readings,
    bool verified_personal_full_name) {
  // A verified surname + given name is not weakened by a place-name collision.
  if (verified_personal_full_name) {
    return true;
  }

  // Curated full reading/surface exceptions for ambiguous system proper nouns.
  // Most originate from the geographic-name ambiguity audit, while some
  // describe grammatical boundaries mistaken for a personal name.
  // Dictionary POS alone does not prove user intent. Other Zenz safeguards,
  // including user-dictionary protection, remain independent.
  // Match the full reading and surface: e.g. 'あきたし/秋田市' must not exempt
  // 'あきたけん/秋田県'.
  constexpr std::pair<absl::string_view, absl::string_view>
      kAmbiguousSystemProperNouns[] = {
      {"あきたし", "秋田市"},
      {"いいだし", "飯田市"},
      {"おたかく", "小高区"},
      {"おまち", "雄町"},
      {"かいたし", "海田市"},
      {"かいし", "甲斐市"},
      {"かさまし", "笠間市"},
      {"きんちょう", "金武町"},
      {"こうせいちょう", "甲西町"},
      {"こうちょう", "国府町"},
      {"さがし", "佐賀市"},
      {"しんてんちょう", "新天町"},
      {"じゅけん", "寿県"},
      {"しばく", "芝区"},
      {"すいたし", "吹田市"},
      {"せいちょう", "瀬居町"},
      {"たくし", "多久市"},
      {"ちずちょう", "智頭町"},
      {"つるし", "都留市"},
      {"ならし", "奈良市"},
      {"のうじょうちょう", "農場町"},
      {"みたし", "三田市"},
      {"みはらし", "三原市"},
      {"やいたし", "矢板市"},
      // Additional P1 collisions reviewed against the PR410 dictionary audit.
      {"あし", "ア市"},
      {"えなし", "恵那市"},
      {"おおいまち", "大井町"},
      {"おく", "小区"},
      {"かいけん", "開県"},
      {"かいほうし", "開封市"},
      {"かけたけん", "カケタ県"},
      {"かこうえき", "河口駅"},
      {"きせいちょう", "紀勢町"},
      {"こうしゅうえき", "杭州駅"},
      {"こがし", "古河市"},
      {"こがし", "古賀市"},
      {"こんごうえき", "金剛駅"},
      {"ごけん", "呉県"},
      {"ごせんし", "五泉市"},
      {"さいかいし", "西海市"},
      {"さくし", "佐久市"},
      {"しきし", "志木市"},
      {"しそうし", "宍粟市"},
      {"しんせいちょう", "真正町"},
      {"しんでんちょう", "新田町"},
      {"じょうとうく", "城東区"},
      {"せいかいけん", "静海県"},
      {"たけん", "タ県"},
      {"たのまち", "田野町"},
      {"だんちょう", "段町"},
      {"ちくさく", "千種区"},
      {"ちゅうけん", "忠県"},
      {"とうけん", "藤県"},
      {"とばし", "鳥羽市"},
      {"なかし", "那珂市"},
      {"にんぎょうし", "人形市"},
      {"はんのうえき", "飯能駅"},
      {"ひたし", "日田市"},
      {"ふうふ", "風府"},
      {"べいし", "米市"},
      // "しまうの" may be missegmented as "しま" + the surname "宇野".
      {"うの", "宇野"},
  };
  for (const auto& [ambiguous_reading, ambiguous_surface] :
       kAmbiguousSystemProperNouns) {
    if (reading == ambiguous_reading && surface == ambiguous_surface) {
      return false;
    }
  }
  return ShouldProtectSystemProperNounReadings(token_readings);
}

}  // namespace mozc::session
