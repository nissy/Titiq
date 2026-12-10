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

#include "absl/strings/string_view.h"
#include "testing/gunit.h"

namespace mozc::session {
namespace {

TEST(ZenzProperNounProtectionTest, V6ReviewedCollisionsExcludeSingleWordNames) {
  const std::vector<std::string> readings = {
      "いこう", "かいとう", "かける", "かこう", "かんじ", "かんせい", "きかん",
      "きせい", "こうえい", "こうかん", "こうし", "こうしょう", "こうせい", "しこう",
      "しんこう", "せいか", "せいかく", "せんだい", "とうこう", "なみ",
  };
  for (const std::string& reading : readings) {
    EXPECT_FALSE(ShouldProtectSystemProperNounReadings({reading})) << reading;
  }
}

TEST(ZenzProperNounProtectionTest, V6ReviewedCollisionsRetainCompoundProtection) {
  const std::vector<std::string> readings = {
      "いこう", "かいとう", "かける", "かこう", "かんじ", "かんせい", "きかん",
      "きせい", "こうえい", "こうかん", "こうし", "こうしょう", "こうせい", "しこう",
      "しんこう", "せいか", "せいかく", "せんだい", "とうこう", "なみ",
  };
  for (const std::string& reading : readings) {
    // These functional and organizational endings are deliberately not
    // in the exception list. A listed name reading must not suppress an
    // entire compound when a non-exception ending follows it.
    EXPECT_TRUE(ShouldProtectSystemProperNounReadings({reading, "けん"}))
        << reading;
    EXPECT_TRUE(ShouldProtectSystemProperNounReadings({reading, "し"}))
        << reading;
    EXPECT_TRUE(ShouldProtectSystemProperNounReadings({reading, "しょうじ"}))
        << reading;
  }
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"なら", "けん"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"さとう", "しょうじ"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"せんだい", "し"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"たかはし"}));
  // The exception logic applies to the whole selected proper expression.
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({"せいか", "いこう"}));
}

TEST(ZenzProperNounProtectionTest, CuratedAmbiguousReadingsAreUnprotected) {
  // Each entry competes with an ordinary Japanese expression. This is a
  // policy regression test, not a claim that every occurrence is ambiguous.
  for (const std::string& reading : std::vector<std::string>{
      "あい",
      "あおい",
      "あかね",
      "あかり",
      "あき",
      "あきた",
      "あさひ",
      "あや",
      "あゆみ",
      "あゆむ",
      "あらい",
      "あんな",
      "いずみ",
      "えり",
      "おか",
      "かい",
      "かおり",
      "かおる",
      "かすみ",
      "かとう",
      "かな",
      "かんだ",
      "きし",
      "きた",
      "きょう",
      "ぎふ",
      "くるみ",
      "けんじ",
      "こう",
      "こうじ",
      "こうち",
      "さくら",
      "さつき",
      "さとう",
      "さとる",
      "しおり",
      "しげる",
      "しずか",
      "しのぶ",
      "しみず",
      "しょう",
      "しょうこ",
      "しんじ",
      "じゅん",
      "すすむ",
      "すずき",
      "すみれ",
      "せいじ",
      "そら",
      "たくみ",
      "たける",
      "とおる",
      "なお",
      "なつ",
      "なら",
      "のぞみ",
      "のぼる",
      "はじめ",
      "はな",
      "はら",
      "はる",
      "はるか",
      "ひかり",
      "ひかる",
      "ひとみ",
      "ひなた",
      "ふじ",
      "まい",
      "まこと",
      "まさる",
      "まもる",
      "みえ",
      "みき",
      "みさき",
      "みどり",
      "みなと",
      "みなみ",
      "みらい",
      "めい",
      "めぐみ",
      "もり",
      "ゆうき",
      "ゆかり",
      "ゆき",
      "ゆめ",
      "ゆり",
      "りく",
      "りょう",
      "れい",
      "れん",
      "わたる",
  }) {
    EXPECT_FALSE(ShouldProtectSystemProperNounReadings({reading})) << reading;
  }
}

TEST(ZenzProperNounProtectionTest, CuratedExceptionsDoNotUnprotectNamedEndings) {
  // The broad exception set must not accidentally disable composite names.
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"なら", "けん"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"さとう", "しょうじ"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"あきた", "けん"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"みえ", "けん"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"ぎふ", "けん"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"こうち", "し"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"かんだ", "しょうじ"}));
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({"あきた"}));
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({"かんだ"}));
}

TEST(ZenzProperNounProtectionTest, SystemProperNounExceptionUsesWholeExpression) {
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({}));
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({"さとう"}));
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({"なら"}));
  EXPECT_FALSE(ShouldProtectSystemProperNounReadings({"さとう", "なら"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"たかはし"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"さとう", "しょうじ"}));
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"ならけん"}));
}

TEST(ZenzProperNounProtectionTest, UnoVerbEndingIsNotLockedAsSystemSurname) {
  // "しまうの" can be misread as "しま" + "宇野". The single surname is
  // ambiguous and must not block context-aware Zenz correction.
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "うの", "宇野", {"うの"}, false));
  // Node boundaries may differ even for the same complete reading/surface.
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "うの", "宇野", {"う", "の"}, false));
  // The reading-only policy must not be globally weakened for other surnames.
  EXPECT_TRUE(ShouldProtectSystemProperNounReadings({"うの"}));

  // A verified full name and distinct names/compounds remain protected.
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "うの", "宇野", {"うの"}, true));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "うのたろう", "宇野太郎", {"うの", "たろう"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "うのしょうじ", "宇野商事", {"うの", "しょうじ"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "うの", "右野", {"うの"}, false));
}

TEST(ZenzProperNounProtectionTest, ReviewedGeographicHomophonesAreSoftByFullPair) {
  // Even if the dictionary chooses a place, a common word or inflected verb
  // can be the intended reading. A single node and a merged path must agree.
  constexpr std::pair<absl::string_view, absl::string_view> kCases[] = {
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
  };
  for (const auto& [reading, surface] : kCases) {
    EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
        reading, surface, {std::string(reading)}, false))
        << std::string(reading) << " / " << std::string(surface);
  }
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "あきたし", "秋田市", {"あきた", "し"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "ならし", "奈良市", {"なら", "し"}, false));
}

TEST(ZenzProperNounProtectionTest, P1GeographicHomophonesShareOneAndMultiNodePolicy) {
  // The exact full pair, rather than the particular node split, is the key.
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "さくし", "佐久市", {"さくし"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "さくし", "佐久市", {"さく", "し"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "こがし", "古河市", {"こが", "し"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "こがし", "古賀市", {"こがし"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "かけたけん", "カケタ県", {"かけた", "けん"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "はんのうえき", "飯能駅", {"はんのう", "えき"}, false));

  // Same reading with another surface, another reading with same surface,
  // and independently verified personal names must not be softened.
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "さくし", "佐久町", {"さくし"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "こがし", "小菓子", {"こがし"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "こがち", "古河市", {"こがち"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "こがし", "古賀市", {"こがし"}, true));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "やまぐちけん", "山口県", {"やまぐち", "けん"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "さとうしょうじ", "佐藤商事", {"さとう", "しょうじ"}, false));
}

TEST(ZenzProperNounProtectionTest, GeographicExceptionPreservesUnrelatedGuards) {
  // A different surface or reading must not be exempt by substring.
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "あきたし", "別の市", {"あきたし"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "あきたけん", "秋田県", {"あきた", "けん"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "ならけん", "奈良県", {"なら", "けん"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "さとうしょうじ", "佐藤商事", {"さとう", "しょうじ"}, false));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "あきたし", "秋田市", {"あきたし"}, true));
  EXPECT_TRUE(ShouldProtectSelectedSystemProperNoun(
      "あきたし", "秋田市", {"あきた", "し"}, true));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "あきた", "秋田", {"あきた"}, false));
  EXPECT_FALSE(ShouldProtectSelectedSystemProperNoun(
      "", "", {}, false));
}

}  // namespace
}  // namespace mozc::session
